use super::*;
use base64::{engine::general_purpose::STANDARD, Engine};
use lopdf::Stream;

pub(super) fn resolved<'a>(d: &'a IncrementalDocument, obj: &'a Object) -> Result<&'a Object> {
    let mut value = obj;
    for _ in 0..128 {
        match value {
            Object::Reference(id) => value = current(d, *id)?,
            _ => return Ok(value),
        }
    }
    Err("Invalid chain of PDF references".into())
}
pub(super) fn page_order(d: &IncrementalDocument) -> Result<Vec<ObjectId>> {
    let root = current(d, d.new_document.trailer.get(b"Root")?.as_reference()?)?
        .as_dict()?
        .get(b"Pages")?
        .as_reference()?;
    let mut pages = Vec::new();
    let mut stack = vec![root];
    let mut seen = HashSet::new();
    while let Some(id) = stack.pop() {
        if !seen.insert(id) {
            return Err("Invalid page tree".into());
        }
        let node = current(d, id)?.as_dict()?;
        if node.get(b"Type")?.as_name()? == b"Page" {
            pages.push(id)
        } else {
            for child in node.get(b"Kids")?.as_array()?.iter().rev() {
                stack.push(child.as_reference()?);
            }
        }
    }
    Ok(pages)
}
pub(super) fn inherited(doc: &Document, id: ObjectId) -> Result<Dictionary> {
    let mut node = doc.get_dictionary(id)?.clone();
    let mut parent = node.get(b"Parent").ok();
    let mut extras = Dictionary::new();
    let mut seen = HashSet::new();
    while let Some(p) = parent {
        let id = p.as_reference()?;
        if !seen.insert(id) {
            return Err("Invalid page ancestry".into());
        }
        let dict = doc.get_dictionary(id)?;
        for key in [b"Resources".as_slice(), b"CropBox", b"MediaBox", b"Rotate"] {
            if !node.has(key) && !extras.has(key) {
                if let Ok(v) = dict.get(key) {
                    extras.set(key, v.clone());
                }
            }
        }
        parent = dict.get(b"Parent").ok();
    }
    for (k, v) in extras {
        node.set(k, v);
    }
    node.remove(b"Parent");
    Ok(node)
}
// Import only reachable objects, remapping references and keeping stream bytes intact.
pub(super) struct Import<'a> {
    pub(super) source: &'a Document,
    pub(super) ids: HashMap<ObjectId, ObjectId>,
}
impl Import<'_> {
    pub(super) fn copy(
        &mut self,
        d: &mut IncrementalDocument,
        obj: Object,
        depth: usize,
    ) -> Result<Object> {
        if depth > 256 {
            return Err("Excessive object nesting".into());
        }
        Ok(match obj {
            Object::Reference(old) => {
                if let Some(mapped) = self.ids.get(&old) {
                    Object::Reference(*mapped)
                } else {
                    let obj = self.source.get_object(old)?.clone();
                    if obj
                        .as_dict()
                        .ok()
                        .and_then(|x| x.get(b"Type").ok())
                        .and_then(|x| x.as_name().ok())
                        .is_some_and(|t| [b"Pages".as_slice(), b"Catalog", b"Page"].contains(&t))
                    {
                        return Err(
                            "The imported object links to a page outside the selection.".into()
                        );
                    }
                    let id = d.new_document.new_object_id();
                    self.ids.insert(old, id);
                    let value = self.copy(d, obj, depth + 1)?;
                    d.new_document.set_object(id, value);
                    Object::Reference(id)
                }
            }
            Object::Array(a) => Object::Array(
                a.into_iter()
                    .map(|o| self.copy(d, o, depth + 1))
                    .collect::<Result<_>>()?,
            ),
            Object::Dictionary(dict) => {
                let mut new = Dictionary::new();
                for (k, v) in dict {
                    new.set(k, self.copy(d, v, depth + 1)?);
                }
                Object::Dictionary(new)
            }
            Object::Stream(mut s) => {
                s.dict = self
                    .copy(d, Object::Dictionary(s.dict), depth + 1)?
                    .as_dict()?
                    .clone();
                Object::Stream(s)
            }
            other => other,
        })
    }
}
fn children(d: &mut IncrementalDocument, id: ObjectId) -> Result<(Dictionary, Vec<Object>)> {
    let dict = current(d, id)?.as_dict()?.clone();
    let kids = dict.get(b"Kids")?.as_array()?.clone();
    Ok((dict, kids))
}
fn adjust_count(d: &mut IncrementalDocument, mut parent: ObjectId, delta: i64) -> Result<()> {
    let mut seen = HashSet::new();
    loop {
        if !seen.insert(parent) {
            return Err("Invalid page ancestry".into());
        }
        let mut dict = current(d, parent)?.as_dict()?.clone();
        dict.set("Count", dict.get(b"Count")?.as_i64()? + delta);
        let next = dict
            .get(b"Parent")
            .ok()
            .map(Object::as_reference)
            .transpose()?;
        d.new_document.set_object(parent, dict);
        match next {
            Some(id) => parent = id,
            None => break,
        }
    }
    Ok(())
}
fn insert(d: &mut IncrementalDocument, at: usize, id: ObjectId) -> Result<()> {
    let order = page_order(d)?;
    if at > order.len() {
        return Err("Unknown insertion point".into());
    }
    let reference = *order.get(at).or(order.last()).ok_or("No reference page")?;
    let parent = current(d, reference)?
        .as_dict()?
        .get(b"Parent")?
        .as_reference()?;
    let (mut tree, mut kids) = children(d, parent)?;
    let i = kids
        .iter()
        .position(|v| v.as_reference().ok() == Some(reference))
        .ok_or("Missing page reference")?;
    kids.insert(i + usize::from(at == order.len()), id.into());
    tree.set("Kids", kids);
    d.new_document.set_object(parent, tree);
    let mut page = current(d, id)?.as_dict()?.clone();
    page.set("Parent", parent);
    d.new_document.set_object(id, page);
    adjust_count(d, parent, 1)
}
pub(super) fn detach(d: &mut IncrementalDocument, page: u32) -> Result<ObjectId> {
    let order = page_order(d)?;
    if order.len() < 2 {
        return Err("Keep at least one page".into());
    }
    let id = *order.get(page as usize).ok_or("Missing page")?;
    let parent = current(d, id)?.as_dict()?.get(b"Parent")?.as_reference()?;
    let (mut tree, mut kids) = children(d, parent)?;
    kids.retain(|v| v.as_reference().ok() != Some(id));
    tree.set("Kids", kids);
    d.new_document.set_object(parent, tree);
    adjust_count(d, parent, -1)?;
    let mut empty = parent;
    loop {
        let branch = current(d, empty)?.as_dict()?;
        if !branch.get(b"Kids")?.as_array()?.is_empty() {
            break;
        }
        let Ok(ancestor) = branch.get(b"Parent").and_then(Object::as_reference) else {
            break;
        };
        let (mut node, mut members) = children(d, ancestor)?;
        members.retain(|v| v.as_reference().ok() != Some(empty));
        node.set("Kids", members);
        d.new_document.set_object(ancestor, node);
        empty = ancestor;
    }
    Ok(id)
}
// Destinations can live in outlines, link actions, name trees or indirect arrays.
// Retarget only explicit local page destinations, preserving view coordinates.
fn retarget(obj: &mut Object, old: ObjectId, new: ObjectId) -> bool {
    match obj {
        Object::Array(a) => {
            if a.first().and_then(|v| v.as_reference().ok()) == Some(old)
                && a.get(1).and_then(|v| v.as_name().ok()).is_some_and(|name| {
                    [
                        b"XYZ".as_slice(),
                        b"Fit",
                        b"FitH",
                        b"FitV",
                        b"FitR",
                        b"FitB",
                        b"FitBH",
                        b"FitBV",
                    ]
                    .contains(&name)
                })
            {
                a[0] = new.into();
                return true;
            }
            let mut changed = false;
            for v in a {
                changed |= retarget(v, old, new);
            }
            changed
        }
        Object::Dictionary(dict) => {
            let mut changed = false;
            for (_, v) in dict.iter_mut() {
                changed |= retarget(v, old, new);
            }
            changed
        }
        _ => false,
    }
}
pub(super) fn delete_page(d: &mut IncrementalDocument, page: u32) -> Result<()> {
    let old = detach(d, page)?;
    crate::forms::remove_widgets(d, old)?;
    let order = page_order(d)?;
    let replacement = order[(page as usize).min(order.len() - 1)];
    let ids: HashSet<_> = d
        .get_prev_documents()
        .objects
        .keys()
        .chain(d.new_document.objects.keys())
        .copied()
        .collect();
    for id in ids {
        let obj = current(d, id)?;
        if !matches!(obj, Object::Dictionary(_) | Object::Array(_)) {
            continue;
        }
        let mut update = obj.clone();
        if retarget(&mut update, old, replacement) {
            d.new_document.set_object(id, update);
        }
    }
    Ok(())
}
pub(super) fn move_page(d: &mut IncrementalDocument, page: u32, at: usize) -> Result<()> {
    let id = page_id(d, page)?;
    let mut dict = current(d, id)?.as_dict()?.clone();
    let mut p = dict.get(b"Parent")?.as_reference()?;
    let mut seen = HashSet::new();
    while seen.insert(p) {
        let parent = current(d, p)?.as_dict()?;
        for key in [b"Resources".as_slice(), b"CropBox", b"MediaBox", b"Rotate"] {
            if !dict.has(key) {
                if let Ok(v) = parent.get(key) {
                    dict.set(key, v.clone());
                }
            }
        }
        if let Ok(next) = parent.get(b"Parent") {
            p = next.as_reference()?
        } else {
            break;
        }
    }
    d.new_document.set_object(id, dict);
    detach(d, page)?;
    insert(d, at, id)
}
// Resolve the name in its source catalog before moving a link into another file.
fn named_destination<'a>(src: &'a Document, name: &[u8]) -> Result<&'a Object> {
    let catalog = src.catalog()?;
    if let Ok(dest) = catalog
        .get_deref(b"Dests", src)
        .and_then(Object::as_dict)
        .and_then(|d| d.get(name))
    {
        return Ok(src.dereference(dest)?.1);
    }
    let root = catalog
        .get_deref(b"Names", src)?
        .as_dict()?
        .get_deref(b"Dests", src)?;
    let mut pending = vec![root];
    let mut visited = HashSet::new();
    while let Some(node) = pending.pop() {
        let dict = src.dereference(node)?.1.as_dict()?;
        if let Ok(names) = dict.get_deref(b"Names", src) {
            for pair in names.as_array()?.chunks_exact(2) {
                if pair[0].as_str().ok() == Some(name) {
                    return Ok(src.dereference(&pair[1])?.1);
                }
            }
        }
        if let Ok(kids) = dict.get_deref(b"Kids", src) {
            for child in kids.as_array()? {
                if visited.insert(child.as_reference()?) {
                    pending.push(child);
                }
            }
        }
    }
    Err("Source link destination is missing".into())
}
// A copied internal link can keep its target only when that page is also copied.
fn import_links(
    d: &mut IncrementalDocument,
    ctx: &mut Import<'_>,
    records: &[(ObjectId, ObjectId)],
) -> Result<()> {
    for (page, _) in records {
        let src = ctx.source;
        let Ok(obj) = src.get_dictionary(*page)?.get(b"Annots") else {
            continue;
        };
        for link in src.dereference(obj)?.1.as_array()? {
            let dict = src.dereference(link)?.1.as_dict()?;
            if dict.get(b"Subtype").and_then(Object::as_name).ok() != Some(b"Link") {
                continue;
            }
            let mut updated = dict.clone();
            let direct = dict.get(b"Dest").ok();
            let action = dict
                .get_deref(b"A", src)
                .ok()
                .and_then(|a| a.as_dict().ok());
            let target = direct.or_else(|| {
                action
                    .filter(|a| a.get(b"S").and_then(Object::as_name).ok() == Some(b"GoTo"))
                    .and_then(|a| a.get(b"D").ok())
            });
            let Some(target) = target else { continue };
            let dest = src.dereference(target)?.1;
            let named = match dest {
                Object::Name(name) | Object::String(name, _) => Some(named_destination(src, name)?),
                _ => None,
            };
            let destination = match named.unwrap_or(dest) {
                Object::Dictionary(dict) => dict.get_deref(b"D", src)?,
                v => v,
            };
            let array = destination.as_array()?;
            let target_page = array.first().ok_or("Empty destination")?.as_reference()?;
            if ctx.ids.contains_key(&target_page) {
                if named.is_none() {
                    continue;
                }
                if direct.is_some() {
                    updated.set("Dest", destination.clone())
                } else {
                    let mut a = action.ok_or("Missing link action")?.clone();
                    a.set("D", destination.clone());
                    updated.set("A", a);
                }
            } else {
                updated.remove(if direct.is_some() { b"Dest" } else { b"A" });
            }
            let old = link.as_reference()?;
            let new = d.new_document.new_object_id();
            ctx.ids.insert(old, new);
            let value = ctx.copy(d, updated.into(), 0)?;
            d.new_document.set_object(new, value);
        }
    }
    Ok(())
}
pub(super) fn import_pages(
    d: &mut IncrementalDocument,
    data: String,
    pages: Vec<u32>,
    at: usize,
) -> Result<()> {
    let source = Document::load_mem(&STANDARD.decode(data)?)?;
    let order = source.get_pages();
    let mut ctx = Import {
        source: &source,
        ids: HashMap::new(),
    };
    let mut records = Vec::new();
    for i in pages {
        let old = *order.get(&(i + 1)).ok_or("Missing source page")?;
        let id = d.new_document.new_object_id();
        ctx.ids.insert(old, id);
        records.push((old, id));
    }
    import_links(d, &mut ctx, &records)?;
    crate::forms::import(d, &mut ctx, &records)?;
    for (index, (old, id)) in records.into_iter().enumerate() {
        let value = ctx.copy(d, inherited(&source, old)?.into(), 0)?;
        d.new_document.set_object(id, value);
        insert(d, at + index, id)?;
    }
    Ok(())
}
pub(super) fn annotations(d: &IncrementalDocument, page: ObjectId) -> Result<Vec<Object>> {
    match current(d, page)?.as_dict()?.get(b"Annots").ok() {
        None | Some(Object::Null) => Ok(vec![]),
        Some(Object::Reference(id)) => Ok(current(d, *id)?.as_array()?.clone()),
        Some(obj) => Ok(obj.as_array()?.clone()),
    }
}
pub(super) fn attach(
    d: &mut IncrementalDocument,
    page: ObjectId,
    annotation: ObjectId,
) -> Result<()> {
    let mut nodes = annotations(d, page)?;
    nodes.push(annotation.into());
    let mut dict = current(d, page)?.as_dict()?.clone();
    dict.set("Annots", nodes);
    d.new_document.set_object(page, dict);
    Ok(())
}
pub(super) fn identity(dict: &Dictionary) -> Option<String> {
    dict.get(b"DrishiReaderID")
        .or_else(|_| dict.get(b"SimplePDFID"))
        .or_else(|_| dict.get(b"NM"))
        .ok()
        .and_then(|v| lopdf::decode_text_string(v).ok())
}
pub(super) fn remove(d: &mut IncrementalDocument, page: ObjectId, key: &str) -> Result<()> {
    let mut nodes = annotations(d, page)?;
    let mut keep = Vec::new();
    let mut popups = HashSet::new();
    for obj in &nodes {
        let node = match obj {
            Object::Reference(id) => current(d, *id)?,
            _ => obj,
        }
        .as_dict()?;
        if identity(node).as_deref() == Some(key) {
            if let Ok(id) = node.get(b"Popup").and_then(Object::as_reference) {
                popups.insert(id);
            }
        }
    }
    for obj in nodes.drain(..) {
        if obj.as_reference().is_ok_and(|id| popups.contains(&id)) {
            continue;
        }
        let node = match obj {
            Object::Reference(id) => current(d, id)?,
            _ => &obj,
        };
        if identity(node.as_dict()?).as_deref() != Some(key) {
            keep.push(obj);
        }
    }
    let mut pd = current(d, page)?.as_dict()?.clone();
    pd.set("Annots", keep);
    d.new_document.set_object(page, pd);
    Ok(())
}
// Keep the destination page object and its annotations so remote marks and
// existing navigation survive an independent change to the page contents.
pub(super) fn copy_page_content(
    d: &mut IncrementalDocument,
    page: u32,
    source_page: u32,
    data: String,
) -> Result<()> {
    let src = Document::load_mem(&STANDARD.decode(data)?)?;
    let source = *src
        .get_pages()
        .get(&(source_page + 1))
        .ok_or("Source page is missing")?;
    let target = page_id(d, page)?;
    let mut content = inherited(&src, source)?;
    content.remove(b"Annots");
    let mut ctx = Import {
        source: &src,
        ids: HashMap::from([(source, target)]),
    };
    let mut copy = ctx.copy(d, content.into(), 0)?.as_dict()?.clone();
    let current_page = current(d, target)?.as_dict()?;
    copy.set("Parent", current_page.get(b"Parent")?.clone());
    if let Ok(annots) = current_page.get(b"Annots") {
        copy.set("Annots", annots.clone());
    }
    d.new_document.set_object(target, copy);
    Ok(())
}
pub(super) fn copy_annotation(
    d: &mut IncrementalDocument,
    page: u32,
    source_page: u32,
    key: String,
    data: String,
) -> Result<()> {
    let src = Document::load_mem(&STANDARD.decode(data)?)?;
    let old = *src
        .get_pages()
        .get(&(source_page + 1))
        .ok_or("Missing source page")?;
    let target = page_id(d, page)?;
    let mut ctx = Import {
        source: &src,
        ids: HashMap::from([(old, target)]),
    };
    for obj in src
        .get_dictionary(old)?
        .get_deref(b"Annots", &src)?
        .as_array()?
    {
        let dict = src.dereference(obj)?.1.as_dict()?;
        if identity(dict).as_deref() == Some(&key) {
            let id = d.new_document.new_object_id();
            if let Ok(old) = obj.as_reference() {
                ctx.ids.insert(old, id);
            }
            let value = ctx.copy(d, Object::Dictionary(dict.clone()), 0)?;
            if let Ok(popup) = value
                .as_dict()?
                .get(b"Popup")
                .and_then(Object::as_reference)
            {
                attach(d, target, popup)?;
            }
            d.new_document.set_object(id, value);
            return attach(d, target, id);
        }
    }
    Err("Missing source annotation".into())
}
pub(super) fn copy_outline(
    d: &mut IncrementalDocument,
    data: String,
    mapping: Vec<Option<u32>>,
) -> Result<()> {
    let src = Document::load_mem(&STANDARD.decode(data)?)?;
    let catalog = d.new_document.trailer.get(b"Root")?.as_reference()?;
    let mut dict = current(d, catalog)?.as_dict()?.clone();
    if let Ok(outlines) = src.catalog()?.get(b"Outlines") {
        let mut ids = HashMap::new();
        for (i, id) in src.get_pages() {
            if let Some(Some(index)) = mapping.get(i as usize - 1) {
                ids.insert(id, page_id(d, *index)?);
            }
        }
        let mut ctx = Import { source: &src, ids };
        dict.set("Outlines", ctx.copy(d, outlines.clone(), 0)?);
    } else {
        dict.remove(b"Outlines");
    }
    d.new_document.set_object(catalog, dict);
    Ok(())
}
pub(super) fn place(
    d: &mut IncrementalDocument,
    page: u32,
    key: String,
    rect: [f32; 4],
    text: Option<String>,
    appearance: Option<String>,
    jpeg: Option<String>,
    pixels: Option<[u32; 2]>,
) -> Result<()> {
    let p = page_id(d, page)?;
    let w = rect[2] - rect[0];
    let h = rect[3] - rect[1];
    if w <= 0.0 || h <= 0.0 {
        return Err("Empty object".into());
    }
    let mut a = dictionary! {"Type"=>"Annot","Rect"=>nums(&rect),"P"=>p,"F"=>4,"NM"=>Object::string_literal(key.as_bytes()),"DrishiReaderID"=>Object::string_literal(key.as_bytes())};
    let (resources, paint) = if let Some(photo) = jpeg {
        let [px, py] = pixels.ok_or("Missing dimensions")?;
        let image=d.new_document.add_object(Stream::new(dictionary!{"Type"=>"XObject","Subtype"=>"Image","Width"=>i64::from(px),"Height"=>i64::from(py),"BitsPerComponent"=>8,"ColorSpace"=>"DeviceRGB","Filter"=>"DCTDecode"},STANDARD.decode(photo)?));
        a.set("Subtype", "Stamp");
        (
            dictionary! {"XObject"=>dictionary!{"Photo"=>image}},
            format!("q {w} 0 0 {h} 0 0 cm /Photo Do Q").into_bytes(),
        )
    } else {
        let t = text.ok_or("Missing text")?;
        a.set("Subtype", "FreeText");
        a.set("Contents", lopdf::text_string(&t));
        a.set("DA", Object::string_literal("0 g /Helv 15 Tf"));
        a.set("Border", vec![0.into(), 0.into(), 0.into()]);
        let encoded = appearance.ok_or("Missing text glyph appearance")?;
        let source = Document::load_mem(&STANDARD.decode(encoded)?)?;
        let source_page = *source
            .get_pages()
            .get(&1)
            .ok_or("Missing appearance page")?;
        let mut importer = Import {
            source: &source,
            ids: HashMap::new(),
        };
        let resources = inherited(&source, source_page)?.get(b"Resources")?.clone();
        let resources = importer.copy(d, resources, 0)?;
        let resources = match resources {
            Object::Reference(id) => current(d, id)?.as_dict()?.clone(),
            value => value.as_dict()?.clone(),
        };
        (resources, source.get_page_content(source_page)?)
    };
    let form=d.new_document.add_object(Stream::new(dictionary!{"Type"=>"XObject","Subtype"=>"Form","BBox"=>nums(&[0.,0.,w,h]),"Resources"=>resources},paint));
    a.set("AP", dictionary! {"N"=>form});
    let id = d.new_document.add_object(a);
    attach(d, p, id)
}
pub(super) fn resize(
    d: &mut IncrementalDocument,
    page: u32,
    key: String,
    rect: [f32; 4],
) -> Result<()> {
    for node in annotations(d, page_id(d, page)?)? {
        let id = node.as_reference()?;
        let mut dict = current(d, id)?.as_dict()?.clone();
        if identity(&dict).as_deref() == Some(&key) {
            dict.set("Rect", nums(&rect));
            d.new_document.set_object(id, dict);
            return Ok(());
        }
    }
    Err("Missing object".into())
}
pub(super) fn photo_page(
    d: &mut IncrementalDocument,
    at: usize,
    size: [f32; 2],
    rect: [f32; 4],
    jpeg: String,
    pixels: [u32; 2],
) -> Result<()> {
    let [px, py] = pixels;
    let image=d.new_document.add_object(Stream::new(dictionary!{"Type"=>"XObject","Subtype"=>"Image","Width"=>i64::from(px),"Height"=>i64::from(py),"BitsPerComponent"=>8,"ColorSpace"=>"DeviceRGB","Filter"=>"DCTDecode"},STANDARD.decode(jpeg)?));
    let [x, y, r, t] = rect;
    let paint = format!("q {} 0 0 {} {x} {y} cm /Photo Do Q", r - x, t - y);
    let content = d
        .new_document
        .add_object(Stream::new(dictionary! {}, paint.into_bytes()));
    let id=d.new_document.add_object(dictionary!{"Type"=>"Page","MediaBox"=>nums(&[0.,0.,size[0],size[1]]),"Resources"=>dictionary!{"XObject"=>dictionary!{"Photo"=>image}},"Contents"=>content});
    insert(d, at, id)
}

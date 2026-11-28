// Everything used for merge decisions is read from the file, including properties
// the native viewer does not expose (such as bookmark styling and appearances).
use super::*;
use serde::Serialize;
use sha2::{Digest, Sha256};

#[derive(Serialize)]
struct Annotation {
    id: Option<String>,
    digest: String,
    dependent: bool,
}
#[derive(Serialize)]
struct Bookmark {
    path: Vec<usize>,
    title: String,
    properties: String,
    style: String,
}
#[derive(Serialize)]
struct Snapshot {
    pages: Vec<Vec<Annotation>>,
    contents: Vec<String>,
    catalog: String,
    outline: Vec<Bookmark>,
}

struct Inspector<'a> {
    doc: &'a Document,
    pages: HashMap<ObjectId, u32>,
}
impl Inspector<'_> {
    fn hash(&self, obj: &Object) -> Result<String> {
        let mut hash = Sha256::new();
        self.feed(obj, &mut hash, &mut HashMap::new(), 0)?;
        Ok(format!("{:x}", hash.finalize()))
    }
    fn feed(
        &self,
        obj: &Object,
        out: &mut Sha256,
        seen: &mut HashMap<ObjectId, usize>,
        depth: usize,
    ) -> Result<()> {
        if depth > 256 {
            return Err("Cannot compare deeply nested PDF objects".into());
        }
        fn bytes(out: &mut Sha256, tag: u8, value: &[u8]) {
            out.update([tag]);
            out.update((value.len() as u64).to_be_bytes());
            out.update(value);
        }
        match obj {
            Object::Reference(id) => {
                if let Some(page) = self.pages.get(id) {
                    bytes(out, b'p', &page.to_be_bytes());
                } else if let Some(index) = seen.get(id) {
                    bytes(out, b'r', &(*index as u64).to_be_bytes());
                } else {
                    seen.insert(*id, seen.len());
                    out.update(b"R");
                    self.feed(self.doc.get_object(*id)?, out, seen, depth + 1)?;
                }
            }
            Object::Stream(s) => {
                self.feed(&Object::Dictionary(s.dict.clone()), out, seen, depth + 1)?;
                bytes(out, b's', &s.content);
            }
            Object::Dictionary(dict) => {
                out.update(b"{");
                let mut pairs: Vec<_> = dict.iter().collect();
                pairs.sort_by_key(|(k, _)| *k);
                for (key, value) in pairs {
                    bytes(out, b'k', key);
                    self.feed(value, out, seen, depth + 1)?;
                }
                out.update(b"}");
            }
            Object::Array(a) => {
                out.update(b"[");
                for value in a {
                    self.feed(value, out, seen, depth + 1)?;
                }
                out.update(b"]");
            }
            Object::String(s, _) => bytes(out, b't', s),
            Object::Name(n) => bytes(out, b'n', n),
            scalar => bytes(out, b'v', format!("{scalar:?}").as_bytes()),
        }
        Ok(())
    }
    fn outline(
        &self,
        parent: &Dictionary,
        path: &mut Vec<usize>,
        seen: &mut HashSet<ObjectId>,
        out: &mut Vec<Bookmark>,
    ) -> Result<()> {
        if path.len() > 128 {
            return Err("Outline nesting exceeds supported depth".into());
        }
        let mut next = parent.get(b"First").ok();
        let mut i = 0;
        while let Some(node) = next {
            let id = node.as_reference()?;
            if !seen.insert(id) {
                return Err("Invalid bookmark tree".into());
            }
            let original = self.doc.get_dictionary(id)?;
            let mut rest = original.clone();
            let title =
                lopdf::decode_text_string(&rest.remove(b"Title").ok_or("Missing bookmark title")?)?;
            for key in [b"First".as_slice(), b"Last", b"Next", b"Prev", b"Parent"] {
                rest.remove(key);
            }
            let mut style = Dictionary::new();
            for key in [b"C".as_slice(), b"F"] {
                if let Some(v) = rest.remove(key) {
                    style.set(key, v);
                }
            }
            path.push(i);
            out.push(Bookmark {
                path: path.clone(),
                title,
                properties: self.hash(&rest.into())?,
                style: self.hash(&style.into())?,
            });
            self.outline(original, path, seen, out)?;
            path.pop();
            next = original.get(b"Next").ok();
            i += 1;
        }
        Ok(())
    }
}
pub(super) fn snapshot(base: &[u8]) -> Result<Vec<u8>> {
    let doc = Document::load_mem(base)?;
    let order = doc.get_pages();
    let inspector = Inspector {
        doc: &doc,
        pages: order.iter().map(|(i, id)| (*id, *i)).collect(),
    };
    let mut catalog = doc.catalog()?.clone();
    catalog.remove(b"Outlines");
    catalog.remove(b"Pages");
    // Preserve document-wide changes (attachments, metadata, form definitions)
    // by asking for a conflict decision when a page/annotation operation cannot replay them.
    let mut globals = dictionary! {"Catalog"=>catalog};
    if let Ok(info) = doc.trailer.get_deref(b"Info", &doc) {
        let mut info = info.as_dict()?.clone();
        info.remove(b"ModDate");
        info.remove(b"CreationDate");
        globals.set("Info", info);
    }
    let catalog = inspector.hash(&globals.into())?;
    let mut contents = vec![];
    let mut pages = vec![];
    for id in order.values() {
        let page = doc.get_dictionary(*id)?;
        let mut content = objects::inherited(&doc, *id)?;
        content.remove(b"Annots");
        contents.push(inspector.hash(&content.into())?);
        let mut annotations = vec![];
        if let Ok(obj) = page.get(b"Annots") {
            let array = doc.dereference(obj)?.1;
            if !matches!(array, Object::Null) {
                let nodes = array.as_array()?;
                let mut popups = HashSet::new();
                for node in nodes {
                    let dict = doc.dereference(node)?.1.as_dict()?;
                    if let (Ok(owner), Ok(popup)) = (
                        node.as_reference(),
                        dict.get(b"Popup").and_then(Object::as_reference),
                    ) {
                        if doc
                            .get_dictionary(popup)?
                            .get(b"Parent")
                            .and_then(Object::as_reference)?
                            == owner
                        {
                            popups.insert(popup);
                        }
                    }
                }
                for node in nodes {
                    if node.as_reference().is_ok_and(|id| popups.contains(&id)) {
                        continue;
                    }
                    let mut dict = doc.dereference(node)?.1.as_dict()?.clone();
                    dict.remove(b"P");
                    let id = objects::identity(&dict);
                    let widget = dict
                        .get(b"Subtype")
                        .is_ok_and(|v| v.as_name().ok() == Some(b"Widget".as_slice()));
                    let dependent = widget || dict.has(b"IRT") || dict.has(b"Parent");
                    annotations.push(Annotation {
                        id,
                        digest: inspector.hash(&dict.into())?,
                        dependent,
                    });
                }
            }
        }
        pages.push(annotations);
    }
    let mut outline = vec![];
    if let Ok(root) = doc.catalog()?.get(b"Outlines") {
        inspector.outline(
            doc.dereference(root)?.1.as_dict()?,
            &mut vec![],
            &mut HashSet::new(),
            &mut outline,
        )?;
    }
    Ok(serde_json::to_vec(&Snapshot {
        pages,
        outline,
        catalog,
        contents,
    })?)
}

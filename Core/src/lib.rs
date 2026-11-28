//! Platform-independent PDF revisions. The output is valid only after its exact base.
use lopdf::{dictionary, Dictionary, Document, IncrementalDocument, Object, ObjectId};
use serde::Deserialize;
mod forms;
mod inspect;
mod markup;
mod objects;
use std::{
    collections::{HashMap, HashSet},
    error::Error,
    io::{self, Write},
    slice,
};
type Result<T> = std::result::Result<T, Box<dyn Error>>;
#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase", deny_unknown_fields)]
enum Edit {
    PhotoPage {
        at: usize,
        size: [f32; 2],
        rect: [f32; 4],
        jpeg: String,
        pixels: [u32; 2],
    },
    ImportPages {
        data: String,
        pages: Vec<u32>,
        at: usize,
    },
    MovePage {
        page: u32,
        at: usize,
    },
    DeletePage {
        page: u32,
    },
    Place {
        page: u32,
        id: String,
        rect: [f32; 4],
        text: Option<String>,
        appearance: Option<String>,
        jpeg: Option<String>,
        pixels: Option<[u32; 2]>,
    },
    Resize {
        page: u32,
        id: String,
        rect: [f32; 4],
    },
    Remove {
        page: u32,
        id: String,
    },
    CopyPageContent {
        page: u32,
        source_page: u32,
        data: String,
    },
    CopyAnnotation {
        page: u32,
        source_page: u32,
        id: String,
        data: String,
    },
    CopyOutline {
        data: String,
        mapping: Vec<Option<u32>>,
    },
    EditMarkup {
        page: u32,
        target: markup::Target,
        change: markup::Change,
    },
    Mark {
        page: u32,
        subtype: String,
        quads: Option<Vec<f32>>,
        rect: [f32; 4],
        color: [f32; 3],
        id: String,
    },
    Bookmark {
        action: String,
        path: Vec<usize>,
        title: Option<String>,
        page: Option<u32>,
        point: Option<[f32; 2]>,
    },
}
fn page_id(d: &IncrementalDocument, page: u32) -> Result<ObjectId> {
    Ok(*objects::page_order(d)?
        .get(page as usize)
        .ok_or("Unknown page")?)
}
fn current(d: &IncrementalDocument, id: ObjectId) -> Result<&Object> {
    Ok(d.new_document
        .objects
        .get(&id)
        .or_else(|| d.get_prev_documents().objects.get(&id))
        .ok_or("Missing PDF object")?)
}
fn nums(a: &[f32]) -> Object {
    Object::Array(a.iter().map(|v| Object::Real(*v)).collect())
}
type Tree = HashMap<ObjectId, Vec<ObjectId>>;
fn read_tree(
    d: &IncrementalDocument,
    id: ObjectId,
    tree: &mut Tree,
    seen: &mut HashSet<ObjectId>,
    depth: usize,
) -> Result<()> {
    if depth > 128 || !seen.insert(id) {
        return Err("Invalid or excessively deep outline".into());
    }
    let mut children = vec![];
    let mut dict = current(d, id)?.as_dict()?;
    let mut key = &b"First"[..];
    while let Ok(obj) = dict.get(key) {
        let child = obj.as_reference()?;
        read_tree(d, child, tree, seen, depth + 1)?;
        children.push(child);
        dict = current(d, child)?.as_dict()?;
        key = b"Next";
    }
    tree.insert(id, children);
    Ok(())
}
fn fix_links(d: &mut IncrementalDocument, id: ObjectId, tree: &Tree) -> Result<i64> {
    let children = &tree[&id];
    let initial = current(d, id)?.as_dict()?.clone();
    let mut dict = initial.clone();
    let mut visible = 0;
    for (i, child) in children.iter().copied().enumerate() {
        let original = current(d, child)?.as_dict()?.clone();
        let mut node = original.clone();
        node.set("Parent", id);
        for (key, next) in [
            ("Prev", i.checked_sub(1).and_then(|j| children.get(j))),
            ("Next", children.get(i + 1)),
        ] {
            if let Some(link) = next {
                node.set(key, *link)
            } else {
                node.remove(key.as_bytes());
            }
        }
        if node != original {
            d.new_document.set_object(child, node);
        }
        visible += 1 + fix_links(d, child, tree)?.max(0);
    }
    if children.is_empty() {
        for key in [b"First".as_slice(), b"Last", b"Count"] {
            dict.remove(key);
        }
    } else {
        dict.set("First", children[0]);
        dict.set("Last", *children.last().unwrap());
        if initial
            .get(b"Count")
            .ok()
            .and_then(|x| x.as_i64().ok())
            .unwrap_or(0)
            < 0
        {
            visible = -visible;
        }
        dict.set("Count", visible);
    }
    if dict != initial {
        d.new_document.set_object(id, dict);
    }
    Ok(visible)
}
fn bookmark(
    d: &mut IncrementalDocument,
    action: &str,
    path: &[usize],
    title: Option<String>,
    page: Option<u32>,
    point: Option<[f32; 2]>,
) -> Result<()> {
    let catalog = d.new_document.trailer.get(b"Root")?.as_reference()?;
    let mut c = current(d, catalog)?.as_dict()?.clone();
    let root = match c.get(b"Outlines") {
        Ok(o) => o.as_reference()?,
        Err(_) if action == "add" || action == "child" => {
            let r = d.new_document.add_object(dictionary! {"Type"=>"Outlines"});
            c.set("Outlines", r);
            d.new_document.set_object(catalog, c);
            r
        }
        Err(e) => return Err(e.into()),
    };
    let mut tree = Tree::new();
    read_tree(d, root, &mut tree, &mut HashSet::new(), 0)?;
    let mut chain = vec![root];
    for i in path {
        chain.push(
            *tree[chain.last().unwrap()]
                .get(*i)
                .ok_or("Bookmark moved")?,
        );
    }
    let mut node = *chain.last().unwrap();
    let parent = *chain.iter().rev().nth(1).unwrap_or(&root);
    let index = path.last().copied().unwrap_or(0);
    let adding = action == "add" || action == "child";
    if node == root && !adding {
        return Err("Select a bookmark first".into());
    }
    if adding {
        node = d.new_document.add_object(Dictionary::new());
        tree.insert(node, vec![]);
        let target = if action == "child" {
            *chain.last().unwrap()
        } else {
            parent
        };
        let siblings = tree.get_mut(&target).unwrap();
        siblings.insert(
            if path.is_empty() || action == "child" {
                siblings.len()
            } else {
                index + 1
            },
            node,
        );
    }
    if adding || action == "rename" || action == "retarget" {
        let mut n = current(d, node)?.as_dict()?.clone();
        if adding || action == "rename" {
            let t = title.ok_or("Missing title")?;
            let bytes = [
                vec![0xfe, 0xff],
                t.encode_utf16().flat_map(u16::to_be_bytes).collect(),
            ]
            .concat();
            n.set("Title", Object::string_literal(bytes));
        }
        if adding || action == "retarget" {
            let [x, y] = point.ok_or("Missing destination")?;
            n.remove(b"A");
            n.set(
                "Dest",
                Object::Array(vec![
                    page_id(d, page.ok_or("Missing page")?)?.into(),
                    Object::Name(b"XYZ".to_vec()),
                    x.into(),
                    y.into(),
                    Object::Null,
                ]),
            );
        }
        d.new_document.set_object(node, n);
    } else {
        let siblings = tree.get_mut(&parent).unwrap();
        match action {
            "delete" => {
                siblings.remove(index);
            }
            "up" if index > 0 => siblings.swap(index, index - 1),
            "down" if index + 1 < siblings.len() => siblings.swap(index, index + 1),
            "indent" if index > 0 => {
                let dest = siblings[index - 1];
                siblings.remove(index);
                tree.get_mut(&dest).unwrap().push(node);
            }
            "outdent" if chain.len() >= 3 => {
                siblings.remove(index);
                let grand = chain[chain.len() - 3];
                tree.get_mut(&grand)
                    .unwrap()
                    .insert(path[path.len() - 2] + 1, node);
            }
            _ => return Err("Cannot move this bookmark there".into()),
        }
    }
    fix_links(d, root, &tree)?;
    Ok(())
}
struct Tail {
    skip: usize,
    data: Vec<u8>,
}
impl Write for Tail {
    fn write(&mut self, b: &[u8]) -> io::Result<usize> {
        let skip = self.skip.min(b.len());
        self.skip -= skip;
        self.data.extend_from_slice(&b[skip..]);
        Ok(b.len())
    }
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
pub fn revision(base: &[u8], json: &[u8]) -> Result<Vec<u8>> {
    if base.len() >= u32::MAX as usize {
        return Err("This writer supports PDFs smaller than 4 GiB.".into());
    }
    let doc = Document::load_mem(base)?;
    if doc.encryption_state.is_some() || doc.trailer.has(b"Encrypt") {
        return Err("Editing encrypted documents requires an encryption-aware writer.".into());
    }
    let mut d = IncrementalDocument::create_from(base.to_vec(), doc);
    for e in serde_json::from_slice::<Vec<Edit>>(json)? {
        match e {
            Edit::PhotoPage {
                at,
                size,
                rect,
                jpeg,
                pixels,
            } => objects::photo_page(&mut d, at, size, rect, jpeg, pixels)?,
            Edit::ImportPages { data, pages, at } => {
                objects::import_pages(&mut d, data, pages, at)?
            }
            Edit::MovePage { page, at } => objects::move_page(&mut d, page, at)?,
            Edit::DeletePage { page } => {
                objects::delete_page(&mut d, page)?;
            }
            Edit::Place {
                page,
                id,
                rect,
                text,
                appearance,
                jpeg,
                pixels,
            } => objects::place(&mut d, page, id, rect, text, appearance, jpeg, pixels)?,
            Edit::Resize { page, id, rect } => objects::resize(&mut d, page, id, rect)?,
            Edit::Remove { page, id } => {
                let p = page_id(&d, page)?;
                objects::remove(&mut d, p, &id)?;
            }
            Edit::CopyPageContent {
                page,
                source_page,
                data,
            } => objects::copy_page_content(&mut d, page, source_page, data)?,
            Edit::CopyAnnotation {
                page,
                source_page,
                id,
                data,
            } => objects::copy_annotation(&mut d, page, source_page, id, data)?,
            Edit::CopyOutline { data, mapping } => objects::copy_outline(&mut d, data, mapping)?,
            Edit::EditMarkup {
                page,
                target,
                change,
            } => markup::edit(&mut d, page, target, change)?,
            Edit::Mark {
                quads,
                page,
                subtype,
                rect,
                color,
                id,
            } => markup::add(
                &mut d,
                page,
                markup::Style { subtype, color },
                rect,
                quads,
                id,
            )?,
            Edit::Bookmark {
                action,
                path,
                title,
                page,
                point,
            } => bookmark(&mut d, &action, &path, title, page, point)?,
        }
    }
    let mut tail = Tail {
        skip: base.len(),
        data: vec![],
    };
    d.save_to(&mut tail)?;
    if base.len().saturating_add(tail.data.len()) >= u32::MAX as usize {
        return Err("The revision exceeds this writer’s 4 GiB limit.".into());
    }
    Ok(tail.data)
}
#[repr(C)]
pub struct Buffer {
    pub data: *mut u8,
    pub len: usize,
    pub failed: i32,
}
#[no_mangle]
pub unsafe extern "C" fn sp_revision(
    base: *const u8,
    len: usize,
    ops: *const u8,
    n: usize,
) -> Buffer {
    buffer(|| {
        revision(
            slice::from_raw_parts(base, len),
            slice::from_raw_parts(ops, n),
        )
    })
}
#[no_mangle]
pub unsafe extern "C" fn sp_inspect(base: *const u8, len: usize) -> Buffer {
    buffer(|| inspect::snapshot(slice::from_raw_parts(base, len)))
}
fn buffer(f: impl FnOnce() -> Result<Vec<u8>> + std::panic::UnwindSafe) -> Buffer {
    let result = std::panic::catch_unwind(f)
        .map_err(|_| "PDF engine rejected this document".to_string())
        .and_then(|r| r.map_err(|e| e.to_string()));
    let (bytes, failed) = match result {
        Ok(b) => (b, 0),
        Err(e) => (e.into_bytes(), 1),
    };
    let b = bytes.into_boxed_slice();
    Buffer {
        len: b.len(),
        data: Box::into_raw(b) as *mut u8,
        failed,
    }
}
#[no_mangle]
pub unsafe extern "C" fn sp_free(data: *mut u8, len: usize) {
    drop(Box::from_raw(std::ptr::slice_from_raw_parts_mut(data, len)));
}

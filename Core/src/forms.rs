// A page widget and its entry in the document field tree must be imported together.
use super::*;
use crate::objects::{resolved, Import};
fn field_name(dict: &Dictionary) -> Result<String> {
    Ok(lopdf::decode_text_string(dict.get(b"T")?)?)
}
pub(super) fn import(
    d: &mut IncrementalDocument,
    ctx: &mut Import<'_>,
    pages: &[(ObjectId, ObjectId)],
) -> Result<()> {
    let src = ctx.source;
    let mut widgets = HashSet::new();
    for (page, _) in pages {
        if let Ok(annots) = src.get_dictionary(*page)?.get(b"Annots") {
            for obj in src.dereference(annots)?.1.as_array()? {
                let annot = src.dereference(obj)?.1.as_dict()?;
                if annot.has_type(b"Widget")
                    || annot.get(b"Subtype").and_then(Object::as_name).ok() == Some(b"Widget")
                {
                    widgets.insert(
                        obj.as_reference()
                            .map_err(|_| "Cannot import a direct form widget")?,
                    );
                }
            }
        }
    }
    if widgets.is_empty() {
        return Ok(());
    }
    let source = src.catalog()?.get_deref(b"AcroForm", src)?.as_dict()?;
    let catalog = d.new_document.trailer.get(b"Root")?.as_reference()?;
    let mut cat = current(d, catalog)?.as_dict()?.clone();
    let old = cat.get(b"AcroForm").ok().cloned();
    let mut form = match &old {
        Some(obj) => resolved(d, obj)?.as_dict()?.clone(),
        None => Dictionary::new(),
    };
    if [source, &form].iter().any(|f| {
        f.has(b"XFA")
            || f.has(b"CO")
            || f.get(b"SigFlags").and_then(Object::as_i64).unwrap_or(0) != 0
    }) {
        return Err("Importing XFA, signed or calculated forms is not supported".into());
    }
    let mut included = HashSet::new();
    for &widget in &widgets {
        let mut id = widget;
        while included.insert(id) {
            let dict = src.get_dictionary(id)?;
            if dict.get(b"FT").and_then(Object::as_name).ok() == Some(b"Sig") {
                return Err("Cannot import a signature field".into());
            }
            ctx.ids.insert(id, d.new_document.new_object_id());
            match dict.get(b"Parent") {
                Ok(parent) => id = parent.as_reference()?,
                Err(_) => break,
            }
        }
    }
    let mut roots = match form.get(b"Fields") {
        Ok(v) => resolved(d, v)?.as_array()?.clone(),
        Err(_) => vec![],
    };
    let mut names = HashSet::new();
    for entry in &roots {
        names.insert(field_name(resolved(d, entry)?.as_dict()?)?);
    }
    let mut renamed = HashMap::new();
    for obj in source.get_deref(b"Fields", src)?.as_array()? {
        let id = obj.as_reference()?;
        if !included.contains(&id) {
            continue;
        }
        let original = field_name(src.get_dictionary(id)?)?;
        let mut name = original.clone();
        let mut n = 2;
        while !names.insert(name.clone()) {
            name = format!("{original} ({n})");
            n += 1;
        }
        if name != original {
            renamed.insert(id, name);
        }
        roots.push(ctx.ids[&id].into());
    }
    // Validate parent links before publishing any widget.
    for &id in &included {
        let dict = src.get_dictionary(id)?;
        let mapped = ctx.ids[&id];
        let mut field = dict.clone();
        if let Ok(parent) = dict.get(b"Parent") {
            let parent = parent.as_reference()?;
            if !src
                .get_dictionary(parent)?
                .get_deref(b"Kids", src)?
                .as_array()?
                .contains(&id.into())
            {
                return Err("Invalid form parent link".into());
            }
        } else {
            if !roots.contains(&mapped.into()) {
                return Err("Widget is missing from the form field tree".into());
            }
            for key in [b"DA".as_slice(), b"Q"] {
                if !field.has(key) {
                    if let Ok(value) = source.get(key) {
                        field.set(key, value.clone());
                    }
                }
            }
        }
        if let Ok(kids) = dict.get_deref(b"Kids", src) {
            let kids = kids
                .as_array()?
                .iter()
                .map(Object::as_reference)
                .collect::<lopdf::Result<Vec<_>>>()?;
            field.set(
                "Kids",
                kids.into_iter()
                    .filter(|child| included.contains(child))
                    .map(Object::Reference)
                    .collect::<Vec<_>>(),
            );
        }
        if let Some(name) = renamed.get(&id) {
            field.set("T", lopdf::text_string(name));
        }
        let value = ctx.copy(d, field.into(), 0)?;
        d.new_document.set_object(mapped, value);
    }
    if let Ok(resources) = source.get_deref(b"DR", src) {
        let mut merged = match form.get(b"DR") {
            Ok(obj) => resolved(d, obj)?.as_dict()?.clone(),
            Err(_) => Dictionary::new(),
        };
        for (category, bindings) in resources.as_dict()? {
            let source_bindings = src.dereference(bindings)?.1;
            // ProcSet is an optional array rather than a resource dictionary.
            if category == b"ProcSet" {
                let mut values = match merged.get(category) {
                    Ok(v) => resolved(d, v)?.as_array()?.clone(),
                    Err(_) => vec![],
                };
                for v in source_bindings.as_array()? {
                    if !values.contains(v) {
                        values.push(v.clone());
                    }
                }
                merged.set(category.clone(), values);
                continue;
            }
            let mut target = match merged.get(category) {
                Ok(v) => resolved(d, v)?.as_dict()?.clone(),
                Err(_) => Dictionary::new(),
            };
            for (name, value) in source_bindings.as_dict()? {
                if let Ok(existing) = target.get(name) {
                    if src.dereference(value)?.1 != resolved(d, existing)? {
                        return Err(
                            "Form resources with the same name have incompatible definitions"
                                .into(),
                        );
                    }
                } else {
                    target.set(name.clone(), ctx.copy(d, value.clone(), 0)?);
                }
            }
            merged.set(category.clone(), target);
        }
        form.set("DR", merged);
    }
    if source
        .get(b"NeedAppearances")
        .and_then(Object::as_bool)
        .unwrap_or(false)
    {
        form.set("NeedAppearances", true);
    }
    form.set("Fields", roots);
    if let Some(Object::Reference(id)) = old {
        d.new_document.set_object(id, form);
    } else {
        cat.set("AcroForm", d.new_document.add_object(form));
        d.new_document.set_object(catalog, cat);
    }
    Ok(())
}
pub(super) fn remove_widgets(d: &mut IncrementalDocument, page: ObjectId) -> Result<()> {
    let widgets: HashSet<_> = crate::objects::annotations(d, page)?
        .into_iter()
        .filter_map(|obj| obj.as_reference().ok())
        .collect();
    if widgets.is_empty() {
        return Ok(());
    }
    let catalog = d.new_document.trailer.get(b"Root")?.as_reference()?;
    let mut cat = current(d, catalog)?.as_dict()?.clone();
    let Ok(form_obj) = cat.get(b"AcroForm").cloned() else {
        return Ok(());
    };
    let mut form = resolved(d, &form_obj)?.as_dict()?.clone();
    let mut removed = HashSet::new();
    fn retain_fields(
        d: &mut IncrementalDocument,
        fields: &[Object],
        widgets: &HashSet<ObjectId>,
        removed: &mut HashSet<ObjectId>,
        depth: usize,
    ) -> Result<Vec<Object>> {
        if depth > 128 {
            return Err("Invalid form tree".into());
        }
        let mut keep = vec![];
        for obj in fields {
            let id = obj.as_reference()?;
            if widgets.contains(&id) {
                removed.insert(id);
                continue;
            }
            let mut field = current(d, id)?.as_dict()?.clone();
            if let Ok(kids) = field.get(b"Kids") {
                let old = resolved(d, kids)?.as_array()?.clone();
                let children = retain_fields(d, &old, widgets, removed, depth + 1)?;
                if children != old {
                    if children.is_empty() {
                        removed.insert(id);
                        continue;
                    }
                    field.set("Kids", children);
                    d.new_document.set_object(id, field);
                }
            }
            keep.push(obj.clone());
        }
        Ok(keep)
    }
    let old = resolved(d, form.get(b"Fields")?)?.as_array()?.clone();
    let keep = retain_fields(d, &old, &widgets, &mut removed, 0)?;
    if removed.is_empty() {
        return Ok(());
    }
    form.set("Fields", keep);
    if let Ok(calculations) = form.get(b"CO") {
        let mut list = resolved(d, calculations)?.as_array()?.clone();
        list.retain(|v| !v.as_reference().is_ok_and(|id| removed.contains(&id)));
        form.set("CO", list);
    }
    if let Object::Reference(id) = form_obj {
        d.new_document.set_object(id, form);
    } else {
        cat.set("AcroForm", form);
        d.new_document.set_object(catalog, cat);
    }
    Ok(())
}

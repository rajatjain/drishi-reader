use super::*;
use std::fmt::Write as _;

#[derive(Deserialize)]
pub(super) struct Style {
    pub(super) subtype: String,
    pub(super) color: [f32; 3],
}

#[derive(Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub(super) enum Change {
    Style(Style),
    Comment { text: String },
    Delete,
}

// Ordinal among text marks only, independent of hidden popups and other annotations.
// Validate the selector against the same PDF revision before writing a change.
#[derive(Deserialize)]
pub(super) struct Target {
    ordinal: usize,
    subtype: String,
    rect: [f32; 4],
    name: Option<String>,
}

fn supported(name: &[u8]) -> bool {
    matches!(
        name,
        b"Highlight" | b"Underline" | b"StrikeOut" | b"Squiggly"
    )
}

fn numbers(d: &IncrementalDocument, object: &Object) -> Result<Vec<f32>> {
    objects::resolved(d, object)?
        .as_array()?
        .iter()
        .map(|n| Ok(objects::resolved(d, n)?.as_float()?))
        .collect()
}

fn rect_quads([l, b, r, t]: [f32; 4]) -> Vec<f32> {
    vec![l, t, r, t, l, b, r, b]
}

fn appearance(
    d: &mut IncrementalDocument,
    rect: [f32; 4],
    points: &[f32],
    style: &Style,
    opacity: f32,
) -> Result<ObjectId> {
    let [x, y, r, t] = rect;
    let [red, green, blue] = style.color;
    if !supported(style.subtype.as_bytes())
        || points.is_empty()
        || points.len() % 8 != 0
        || r <= x
        || t <= y
        || !points.iter().all(|v| v.is_finite())
        || !style.color.iter().all(|c| (0.0..=1.0).contains(c))
    {
        return Err("Invalid text markup geometry or style".into());
    }
    let mut paint = format!("q /GS gs {red} {green} {blue} rg {red} {green} {blue} RG\n");
    for quad in points.chunks_exact(8) {
        let pt = |i: usize| (quad[i] - x, quad[i + 1] - y);
        let (a, b, c, e) = (pt(0), pt(2), pt(4), pt(6));
        // Acrobat Z order and ISO counterclockwise order use opposite second edges.
        let z_order = (b.0 - a.0) * (e.0 - c.0) + (b.1 - a.1) * (e.1 - c.1) >= 0.;
        let (tl, tr, bl, br) = if z_order { (a, b, c, e) } else { (e, c, a, b) };
        if style.subtype == "Highlight" {
            writeln!(
                paint,
                "{} {} m {} {} l {} {} l {} {} l h f",
                tl.0, tl.1, tr.0, tr.1, br.0, br.1, bl.0, bl.1
            )?;
        } else {
            let height = (tl.0 - bl.0).hypot(tl.1 - bl.1).max(0.01);
            let width = (height / 16.).clamp(0.5, 2.);
            let f = if style.subtype == "StrikeOut" {
                0.5
            } else {
                width / (2. * height)
            };
            let start = (bl.0 + (tl.0 - bl.0) * f, bl.1 + (tl.1 - bl.1) * f);
            let end = (br.0 + (tr.0 - br.0) * f, br.1 + (tr.1 - br.1) * f);
            writeln!(paint, "{width} w {} {} m", start.0, start.1)?;
            if style.subtype == "Squiggly" {
                let steps = ((end.0 - start.0).hypot(end.1 - start.1) / (2. * width))
                    .ceil()
                    .clamp(1., 4096.) as usize;
                for i in 1..steps {
                    let k = i as f32 / steps as f32;
                    let h = if i % 2 == 1 { 2. * width / height } else { 0. };
                    writeln!(
                        paint,
                        "{} {} l",
                        start.0 + (end.0 - start.0) * k + (tl.0 - bl.0) * h,
                        start.1 + (end.1 - start.1) * k + (tl.1 - bl.1) * h
                    )?;
                }
            }
            writeln!(paint, "{} {} l S", end.0, end.1)?;
        }
    }
    paint.push('Q');
    let mut gs = dictionary! {"Type"=>"ExtGState", "ca"=>opacity, "CA"=>opacity};
    if style.subtype == "Highlight" {
        gs.set("BM", "Multiply");
    }
    Ok(d.new_document.add_object(lopdf::Stream::new(
        dictionary! {
            "Type"=>"XObject","Subtype"=>"Form","BBox"=>nums(&[0.,0.,r-x,t-y]),
            "Resources"=>dictionary!{"ExtGState"=>dictionary!{"GS"=>gs}}
        },
        paint.into_bytes(),
    )))
}

pub(super) fn add(
    d: &mut IncrementalDocument,
    page: u32,
    style: Style,
    rect: [f32; 4],
    quads: Option<Vec<f32>>,
    id: String,
) -> Result<()> {
    let p = page_id(d, page)?;
    let points = quads.unwrap_or_else(|| rect_quads(rect));
    let ap = appearance(d, rect, &points, &style, 1.)?;
    let mark = d.new_document.add_object(dictionary!{
        "Type"=>"Annot","Subtype"=>Object::Name(style.subtype.into_bytes()),"Rect"=>nums(&rect),
        "QuadPoints"=>nums(&points),"C"=>nums(&style.color),"F"=>4,"P"=>p,"AP"=>dictionary!{"N"=>ap},
        "NM"=>Object::string_literal(id.as_bytes()),"DrishiReaderID"=>Object::string_literal(id.as_bytes())
    });
    objects::attach(d, p, mark)
}

pub(super) fn edit(
    d: &mut IncrementalDocument,
    page: u32,
    target: Target,
    change: Change,
) -> Result<()> {
    let p = page_id(d, page)?;
    let mut nodes = objects::annotations(d, p)?;
    let mut ordinal = 0;
    let mut index = None;
    for (i, node) in nodes.iter().enumerate() {
        let dict = objects::resolved(d, node)?.as_dict()?;
        if dict
            .get(b"Subtype")
            .and_then(Object::as_name)
            .is_ok_and(supported)
        {
            if ordinal == target.ordinal {
                index = Some(i);
                break;
            }
            ordinal += 1;
        }
    }
    let i = index.ok_or("The selected annotation is no longer on this page.")?;
    let mut dict = objects::resolved(d, &nodes[i])?.as_dict()?.clone();
    let rect: [f32; 4] = numbers(d, dict.get(b"Rect")?)?
        .try_into()
        .map_err(|_| "Invalid annotation rectangle")?;
    if dict.get(b"Subtype")?.as_name()? != target.subtype.as_bytes()
        || !rect
            .iter()
            .zip(target.rect)
            .all(|(v, expected)| (*v - expected).abs() < 0.1)
        || target.name.is_some() && objects::identity(&dict) != target.name
    {
        return Err("The selected annotation changed. Select it again.".into());
    }
    let flags = dict.get(b"F").and_then(Object::as_i64).unwrap_or(0);
    if flags & (64 | 128) != 0 {
        return Err("This annotation is locked.".into());
    }
    if !matches!(change, Change::Delete) {
        match change {
            Change::Style(style) => {
                let points = match dict.get(b"QuadPoints") {
                    Ok(q) => numbers(d, q)?,
                    Err(_) => rect_quads(rect),
                };
                let opacity = dict.get(b"CA").and_then(Object::as_float).unwrap_or(1.);
                let ap = appearance(d, rect, &points, &style, opacity)?;
                dict.set("Subtype", Object::Name(style.subtype.into_bytes()));
                dict.set("C", nums(&style.color));
                dict.set("AP", dictionary! {"N"=>ap});
                dict.remove(b"AS");
            }
            Change::Comment { text } => {
                if flags & 512 != 0 {
                    return Err("The annotation comment is locked.".into());
                }
                dict.set("Contents", lopdf::text_string(&text));
                dict.remove(b"RC");
            }
            Change::Delete => unreachable!(),
        }
        if let Ok(id) = nodes[i].as_reference() {
            d.new_document.set_object(id, dict);
            return Ok(());
        }
        nodes[i] = dict.into();
    } else {
        let mut removed = HashSet::new();
        if let Ok(id) = nodes[i].as_reference() {
            removed.insert(id);
        }
        if let Ok(id) = dict.get(b"Popup").and_then(Object::as_reference) {
            removed.insert(id);
        }
        nodes.remove(i);
        // Replies and their popup objects belong to the annotation's thread.
        loop {
            let count = removed.len();
            for node in &nodes {
                let a = objects::resolved(d, node)?.as_dict()?;
                if [b"IRT".as_slice(), b"Parent"].iter().any(|key| {
                    a.get(key)
                        .and_then(Object::as_reference)
                        .is_ok_and(|id| removed.contains(&id))
                }) {
                    if let Ok(id) = node.as_reference() {
                        removed.insert(id);
                    }
                    if let Ok(id) = a.get(b"Popup").and_then(Object::as_reference) {
                        removed.insert(id);
                    }
                }
            }
            if count == removed.len() {
                break;
            }
        }
        nodes.retain(|node| !node.as_reference().is_ok_and(|id| removed.contains(&id)));
    }
    let mut pd = current(d, p)?.as_dict()?.clone();
    pd.set("Annots", nodes);
    d.new_document.set_object(p, pd);
    Ok(())
}

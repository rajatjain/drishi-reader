"""Round-trip the shipping Rust writer through MuPDF, Poppler and qpdf. Requires PyMuPDF."""
import json
import subprocess
import tempfile
from pathlib import Path
import pymupdf as mupdf

root = Path(__file__).resolve().parents[1]
manifest = root / "Core/Cargo.toml"
subprocess.run(["cargo", "build", "--locked", "--release", "--manifest-path", manifest, "--example", "revise"], check=True)
writer = root / "Core/target/release/examples/revise"

def run(directory, compressed):
    pdf = directory / "reader.pdf"
    with mupdf.open() as doc:
        for word in ["First chapter", "Second chapter"]:
            page = doc.new_page(width=300, height=400)
            page.insert_text((25, 100), word)
        doc.set_toc([[1, "Existing", 1], [2, "Section", 2]])
        page = doc[1]
        page.add_text_annot((180, 240), "Existing external comment")
        doc.save(pdf, use_objstms=int(compressed))
    def edit(operations):
        original = pdf.read_bytes()
        spec = directory / "edits.json"
        spec.write_text(json.dumps(operations))
        appended = int(subprocess.check_output([writer, pdf, spec]))
        result = pdf.read_bytes()
        assert result.startswith(original) and len(result) == len(original) + appended
        subprocess.run(["qpdf", "--check", pdf], stdout=subprocess.DEVNULL, check=True)
    def bookmark(action, path, **kwargs):
        return {"kind":"bookmark","action":action,"path":path,**kwargs}
    before_render = directory / "before"
    after_render = directory / "after"
    def render(path):
        subprocess.run(["pdftoppm", "-f", "1", "-l", "1", "-singlefile", "-r", "72", pdf, path], check=True)
        return path.with_suffix(".ppm").read_bytes()
    before = render(before_render)
    types = ["Highlight", "Underline", "StrikeOut"]
    edit([{"kind":"mark","subtype":kind,"page":0,"id":kind,"color":[1,0,0],
           "rect":[26,297-20*i,96,310-20*i]} for i, kind in enumerate(types)])
    assert before != render(after_render)
    edit([bookmark("rename",[0,0],title="Résumé"),
          bookmark("child",[0,0],title="§ 3",page=1,point=[25,300])])
    with mupdf.open(pdf) as doc:
        assert doc.get_toc() == [[1,"Existing",1],[2,"Résumé",2],[3,"§ 3",2]]
        page = doc[0]
        marks = list(page.annots())
        assert [a.type[1] for a in marks] == types
        assert all(a.colors["stroke"] == [1,0,0] and len(a.vertices)==4 for a in marks)
        marks[0].set_colors(stroke=[0,1,0])
        marks[0].update()
        marks[0].set_info(content="Edited in MuPDF")
        second = doc[1]
        assert next(second.annots()).info["content"] == "Existing external comment"
        doc.saveIncr()
    edit([bookmark("retarget",[0,0,0],page=0,point=[20,200])])
    with mupdf.open(pdf) as doc:
        assert doc.get_toc()[-1] == [3,"§ 3",1]
        page=doc[0]
        note=next(page.annots())
        assert note.info["content"] == "Edited in MuPDF" and note.colors["stroke"] == [0,1,0]
    xml = directory / "poppler.xml"
    subprocess.run(["pdftohtml", "-xml", "-i", pdf, xml], check=True, stdout=subprocess.DEVNULL)
    assert "Résumé" in xml.read_text() and "§ 3" in xml.read_text()
    edit([bookmark("add",[0],title="Appendix",page=1,point=[20,200]),
          bookmark("up",[1]), bookmark("down",[0]), bookmark("indent",[1]),
          bookmark("outdent",[0,1]), bookmark("delete",[1])])
    with mupdf.open(pdf) as doc:
        assert doc.get_toc() == [[1,"Existing",1],[2,"Résumé",2],[3,"§ 3",1]]
    encrypted = directory / "encrypted.pdf"
    subprocess.run(["qpdf","--encrypt","--user-password=","--owner-password=owner",
                    "--bits=256","--",pdf,encrypted],check=True)
    original = encrypted.read_bytes()
    attempt = subprocess.run([writer,encrypted,directory/"edits.json"],capture_output=True)
    assert attempt.returncode != 0 and encrypted.read_bytes() == original
    print(f"Passed Rust → MuPDF edit/save → Rust → MuPDF/Poppler (object streams={compressed})")

for compressed in (False,True):
    with tempfile.TemporaryDirectory() as folder:
        run(Path(folder), compressed)

def verify_page_edits(directory):
    import base64
    import shutil
    source = directory / "source.pdf"
    shutil.copy(root / "Tests/Fixtures/preservation/full.pdf",source)
    # Exercise both an indirect name-tree destination and the existing direct GoTo.
    with mupdf.open(source) as doc:
        target = doc[1].xref
        catalog = doc.pdf_catalog()
        doc.xref_set_key(catalog,"Names",f"<< /Dests << /Names [(section) [{target} 0 R /Fit]] >> >>")
        link = doc[0].get_links()[0]["xref"]
        doc.xref_set_key(link,"A","<< /S /GoTo /D (section) >>")
        doc.saveIncr()
    original = source.read_bytes()
    def edit(path, ops):
        spec=directory/"ops.json";spec.write_text(json.dumps(ops))
        subprocess.run([writer,path,spec],check=True,stdout=subprocess.DEVNULL)
        subprocess.run(["qpdf","--check",path],check=True,stdout=subprocess.DEVNULL)
    def fields(path):
        tree=json.loads(subprocess.check_output(["qpdf","--json","--json-key=acroform",path]))
        return [(f["fullname"],f["value"]) for f in tree["acroform"]["fields"]]
    def copied(path,pages,at=0):
        edit(path,[{"kind":"importPages","data":base64.b64encode(original).decode(),"pages":pages,"at":at}])
    deleted=directory/"deleted.pdf";shutil.copy(source,deleted)
    edit(deleted,[{"kind":"deletePage","page":1}])
    with mupdf.open(deleted) as doc:
        assert doc.get_toc()[-1][2]==2 and doc[0].get_links()[0]["page"]==1
        assert "Page 3" in doc[1].get_text()
    assert fields(deleted)==[]
    for selected in ([1],[0,1,2],[0]):
        out=directory/"copied.pdf";shutil.copy(root/"Tests/Fixtures/preservation/insert.pdf",out)
        copied(out,selected)
        assert fields(out)==([("Passenger","u:Ada")] if 1 in selected else [])
        if 1 in selected:
            copied(out,[1],len(selected))
            assert sorted(fields(out))==[("Passenger","u:Ada"),("Passenger (2)","u:Ada")]
        if list(selected)==[0,1,2]:
            with mupdf.open(out) as doc: assert doc[0].get_links()[0]["page"]==1
    # A selected child of a field spanning pages must not pull in its unselected sibling.
    hierarchy=directory/"hierarchy.pdf";shutil.copy(source,hierarchy)
    with mupdf.open(hierarchy) as doc:
        first=next(doc[1].widgets()).xref;parent=doc.get_new_xref();second=doc.get_new_xref()
        doc.update_object(parent,f"<</T (Group) /FT /Tx /V (Ada) /Kids [{first} 0 R {second} 0 R]>>")
        doc.xref_set_key(first,"Parent",f"{parent} 0 R");doc.xref_set_key(first,"T","null")
        doc.update_object(second,f"<</Type /Annot /Subtype /Widget /Parent {parent} 0 R /P {doc[2].xref} 0 R /Rect [1 2 3 4]>>")
        doc.xref_set_key(doc[2].xref,"Annots",f"[{second} 0 R]")
        doc.xref_set_key(doc.pdf_catalog(),"AcroForm/Fields",f"[{parent} 0 R]")
        doc.saveIncr()
    out=directory/"partial.pdf";shutil.copy(root/"Tests/Fixtures/preservation/insert.pdf",out)
    edit(out,[{"kind":"importPages","data":base64.b64encode(hierarchy.read_bytes()).decode(),"pages":[1],"at":0}])
    assert fields(out)==[("Group","u:Ada")]
    assert source.read_bytes()==original
    print("Passed deletion, named and direct navigation, form registration, partial field trees and field-name collisions")

with tempfile.TemporaryDirectory() as folder:
    verify_page_edits(Path(folder))

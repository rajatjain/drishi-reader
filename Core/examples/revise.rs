//! Test harness: apply JSON edits to an existing file, using the library shipped in the app.
use std::{env, fs, io::Write};
fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args = env::args().collect::<Vec<_>>();
    let base = fs::read(&args[1])?;
    let edits = fs::read(&args[2])?;
    let tail = drishi_reader_core::revision(&base, &edits)?;
    fs::OpenOptions::new()
        .append(true)
        .open(&args[1])?
        .write_all(&tail)?;
    println!("{}", tail.len());
    Ok(())
}

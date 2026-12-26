// Copyright (C) 2026 Adam Sanchez
// SPDX-License-Identifier: GPL-3.0-or-later

//! Reads requests and writes answers, each one line of JSON.
//!
//! Request: {"columns": 80, "frames": "page" | "all" | "none", "snapshot": {…}}
//! Without a snapshot, the last one is laid out again.
//! Answer: a `Page`, or {"error": "…"}.

use cellpage::{Frames, Snapshot, lay_out};
use std::io::{BufRead, Write};

#[derive(serde::Deserialize)]
struct Request {
    columns: u16,
    #[serde(default)]
    frames: Frames,
    snapshot: Option<Snapshot>,
}

fn answer(line: &str, last: &mut Option<Snapshot>) -> Result<String, String> {
    let request: Request = serde_json::from_str(line).map_err(|e| e.to_string())?;
    if request.snapshot.is_some() {
        *last = request.snapshot;
    }
    let page = last.as_ref().ok_or("no snapshot yet")?;
    serde_json::to_string(&lay_out(page, request.columns, request.frames)).map_err(|e| e.to_string())
}

fn serve() -> std::io::Result<()> {
    let mut last = None;
    let mut out = std::io::stdout().lock();
    for line in std::io::stdin().lock().lines() {
        let reply = answer(&line?, &mut last)
            .unwrap_or_else(|message| serde_json::json!({ "error": message }).to_string());
        writeln!(out, "{reply}")?;
        out.flush()?;
    }
    Ok(())
}

fn main() -> std::io::Result<()> {
    // Pages may nest deeply, and layout follows them.
    std::thread::Builder::new().stack_size(1 << 30).spawn(serve)?.join().unwrap_or_else(|_| std::process::exit(1))
}

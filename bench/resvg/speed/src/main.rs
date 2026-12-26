//! What speed.zig does, with resvg. See README.md.

use resvg::{tiny_skia, usvg};
use std::alloc::{GlobalAlloc, Layout, System};
use std::sync::atomic::{AtomicBool, AtomicI64, Ordering::Relaxed};
use std::time::Duration;
use usvg::fontdb;

/// Counts the bytes that live on top of malloc, once it is on.
struct Count;

static ON: AtomicBool = AtomicBool::new(false);
static LIVE: AtomicI64 = AtomicI64::new(0);
static PEAK: AtomicI64 = AtomicI64::new(0);

fn change(bytes: i64) {
    if ON.load(Relaxed) {
        let live = LIVE.fetch_add(bytes, Relaxed) + bytes;
        PEAK.fetch_max(live, Relaxed);
    }
}

unsafe impl GlobalAlloc for Count {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        change(layout.size() as i64);
        unsafe { System.alloc(layout) }
    }
    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        change(layout.size() as i64);
        unsafe { System.alloc_zeroed(layout) }
    }
    unsafe fn dealloc(&self, pointer: *mut u8, layout: Layout) {
        change(-(layout.size() as i64));
        unsafe { System.dealloc(pointer, layout) }
    }
    unsafe fn realloc(&self, pointer: *mut u8, layout: Layout, size: usize) -> *mut u8 {
        change(size as i64 - layout.size() as i64);
        unsafe { System.realloc(pointer, layout, size) }
    }
}

#[global_allocator]
static COUNT: Count = Count;

#[repr(C)]
struct Timespec {
    seconds: i64,
    nanoseconds: i64,
}

unsafe extern "C" {
    fn clock_gettime(clock: i32, time: *mut Timespec) -> i32;
}

/// CPU time of the process.
fn now() -> Duration {
    let mut time = Timespec { seconds: 0, nanoseconds: 0 };
    unsafe { clock_gettime(2, &mut time) };
    Duration::new(time.seconds as u64, time.nanoseconds as u32)
}

fn median(mut work: impl FnMut()) -> u128 {
    let mut samples = Vec::with_capacity(2000);
    let mut all = Duration::ZERO;
    while samples.len() < 3 || (all < Duration::from_millis(20) && samples.len() < 2000) {
        let start = now();
        work();
        let time = now().saturating_sub(start);
        all += time;
        samples.push(time);
    }
    samples.sort();
    samples[samples.len() / 2].as_nanos()
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let [_, mode, list, fonts] = &args[..] else { panic!("usage: speed time|memory LIST FONTS") };
    ON.store(mode == "memory", Relaxed);

    let mut database = fontdb::Database::new();
    let mut paths: Vec<_> = std::fs::read_dir(fonts).unwrap().map(|e| e.unwrap().path()).collect();
    paths.retain(|p| p.extension().is_some_and(|e| e == "ttf" || e == "otf"));
    paths.sort();
    for path in paths {
        database.load_font_file(path).unwrap();
    }
    database.set_serif_family("Noto Serif");
    database.set_sans_serif_family("Noto Sans");
    database.set_cursive_family("Yellowtail");
    database.set_fantasy_family("Sedgwick Ave Display");
    database.set_monospace_family("Noto Mono");
    let font = usvg::FontdbResolver::new(move || database);

    for line in std::fs::read_to_string(list).unwrap().lines() {
        let (width, path) = line.split_once(' ').unwrap();
        let width: u32 = width.parse().unwrap();
        let bytes = std::fs::read(path).unwrap();
        let options = usvg::Options {
            resources_dir: std::path::Path::new(path).parent().map(|p| p.to_owned()),
            font_family: "Noto Serif".into(),
            ..Default::default()
        };
        let parse = || {
            let resolvers = usvg::Resolvers { font: &font, ..Default::default() };
            usvg::Tree::from_data(&bytes, &options, &resolvers)
        };
        // The first use of a font reads it.
        drop(parse());
        let before = LIVE.load(Relaxed);
        PEAK.store(before, Relaxed);
        let Ok(tree) = parse() else {
            println!("-");
            continue;
        };
        let parse_peak = PEAK.load(Relaxed) - before;
        let kept = LIVE.load(Relaxed) - before;

        let size = tree.size();
        let height = (width as f32 * size.height() / size.width()).round().max(1.0) as u32;
        let transform = tiny_skia::Transform::from_scale(
            width as f32 / size.width(),
            height as f32 / size.height(),
        );
        let mut image = tiny_skia::Pixmap::new(width, height).unwrap();
        let live = LIVE.load(Relaxed);
        PEAK.store(live, Relaxed);
        resvg::render(&tree, transform, &mut image.as_mut());
        let peak = parse_peak.max(kept + PEAK.load(Relaxed) - live);
        if mode == "memory" {
            println!("{parse_peak} {peak}");
            continue;
        }
        let parsing = median(|| drop(parse()));
        let drawing = median(|| {
            image.fill(tiny_skia::Color::TRANSPARENT);
            resvg::render(&tree, transform, &mut image.as_mut());
        });
        println!("{parsing} {drawing}");
    }
}

//! The PNG decoders in Rust: the same arguments and lines as `C/peers.c`.
use std::{env, fs, io::Cursor, time::Instant};
use zune_core::{bit_depth::ByteEndian, options::DecoderOptions};

struct Job<'a> { bytes: &'a [u8], rgba: bool, room: Vec<u8>, last: Option<Box<dyn std::any::Any>>, made: (usize, usize) }
type Decode = fn(&mut Job) -> Option<(bool, usize)>;

macro_rules! by_png { ($name:ident, $png:ident) => {
    fn $name(job: &mut Job) -> Option<(bool, usize)> {
        let mut decoder = $png::Decoder::new(Cursor::new(job.bytes));
        decoder.set_transformations(if job.rgba { $png::Transformations::EXPAND | $png::Transformations::STRIP_16 | $png::Transformations::ALPHA } else { $png::Transformations::IDENTITY });
        let mut reader = decoder.read_info().ok()?;
        let (color, _) = reader.output_color_type();
        let info = reader.next_frame(&mut job.room).ok()?;
        let count = info.buffer_size();
        // (It has no way from gray to RGB.)
        if job.rgba && color == $png::ColorType::GrayscaleAlpha {
            for i in (0..count / 2).rev() { let (g, a) = (job.room[2 * i], job.room[2 * i + 1]); job.room[4 * i..4 * i + 4].copy_from_slice(&[g, g, g, a]); }
            return Some((true, count * 2));
        }
        Some((true, count))
    }
} }
by_png!(by_png, png);
by_png!(by_png_main, png_main);

fn by_zune(job: &mut Job) -> Option<(bool, usize)> {
    let options = DecoderOptions::new_fast().set_max_width(1 << 20).set_max_height(1 << 20).set_byte_endian(ByteEndian::BE);
    let options = if job.rgba { options.png_set_add_alpha_channel(true).png_set_strip_to_8bit(true) } else { options };
    let mut decoder = zune_png::PngDecoder::new_with_options(zune_core::bytestream::ZCursor::new(job.bytes), options);
    decoder.decode_headers().ok()?;
    let count = decoder.output_buffer_size()?;
    let channels = decoder.colorspace()?.num_components();
    decoder.decode_into(&mut job.room[..count]).ok()?;
    if job.rgba && channels == 2 {
        for i in (0..count / 2).rev() { let (g, a) = (job.room[2 * i], job.room[2 * i + 1]); job.room[4 * i..4 * i + 4].copy_from_slice(&[g, g, g, a]); }
        return Some((true, count * 2));
    }
    Some((true, count))
}
fn zen(job: &mut Job, threads: usize) -> Option<(bool, usize)> {
    let config = zenpng::PngDecodeConfig::default().with_max_pixels(1 << 32).with_max_threads(threads);
    // Its RGBA converts colors too, which nobody else here does.
    if job.rgba { return None }
    let decoded = zenpng::decode(job.bytes, &config, &enough::Unstoppable).ok()?;
    let bytes = decoded.pixels.as_contiguous_bytes()?;
    job.made = (bytes.as_ptr() as usize, bytes.len());
    job.last = Some(Box::new(decoded));
    Some((false, job.made.1))
}
fn by_zenpng(job: &mut Job) -> Option<(bool, usize)> { zen(job, 1) }
fn by_zenpng_threads(job: &mut Job) -> Option<(bool, usize)> { zen(job, 0) }

fn counts() -> (u64, u64) {
    // Safe: the call fills the structure it's given.
    unsafe {
        let mut info: libc::rusage_info_v4 = std::mem::zeroed();
        libc::proc_pid_rusage(libc::getpid(), libc::RUSAGE_INFO_V4, &mut info as *mut _ as *mut libc::rusage_info_t);
        (info.ri_instructions, info.ri_cycles)
    }
}

fn main() {
    let arguments: Vec<String> = env::args().skip(1).collect();
    if arguments.len() < 3 { eprintln!("usage: peers-rust rgba|native MILLISECONDS LIST [DECODER…]"); std::process::exit(2) }
    let rgba = arguments[0] == "rgba";
    let budget: u128 = arguments[1].parse::<u128>().unwrap() * 1_000_000;
    let decoders: [(&str, Decode); 5] = [("png", by_png), ("png (main)", by_png_main), ("zune-png", by_zune), ("zenpng", by_zenpng), ("zenpng, threads", by_zenpng_threads)];
    for path in fs::read_to_string(&arguments[2]).unwrap().lines() {
        let bytes = fs::read(path).unwrap();
        let word = |at: usize| u32::from_be_bytes(bytes[at..at + 4].try_into().unwrap());
        let (width, height) = (word(16), word(20));
        let mut job = Job { bytes: &bytes, rgba, room: vec![1; width as usize * height as usize * 8 + 64], last: None, made: (0, 0) };
        for (name, decode) in decoders {
            if arguments.len() > 3 && !arguments[3..].iter().any(|n| n == name) { continue }
            let Some((is_in_room, count)) = decode(&mut job) else { continue };
            // Safe: what it decoded last is kept with the job.
            let sum = crc32fast::hash(if is_in_room { &job.room[..count] } else { unsafe { std::slice::from_raw_parts(job.made.0 as *const u8, count) } });
            let (mut best, mut rounds, mut spent) = (u128::MAX, 0, 0);
            let before = counts();
            let least_rounds = if budget == 0 { 1 } else { 5 };
            while spent < budget || rounds < least_rounds {
                let start = Instant::now();
                decode(&mut job);
                let time = start.elapsed().as_nanos();
                best = best.min(time);
                spent += time;
                rounds += 1;
            }
            let after = counts();
            println!("{name}\t{path}\t{width}\t{height}\t{count}\t{best}\t{}\t{}\t{sum:08x}", (after.0 - before.0) / rounds, (after.1 - before.1) / rounds);
        }
    }
}

//! The PNG encoders in Rust: the same arguments and lines as `C/encode.c`.
use std::{env, fs, time::Instant};
use zune_core::{bit_depth::BitDepth, colorspace::ColorSpace, options::{EncoderOptions, PngCompression}};

struct Image { pixels: Vec<u8>, width: u32, height: u32, channels: usize }
type Encode = fn(&Image, u8, &rayon::ThreadPool, Vec<u8>) -> Option<Vec<u8>>;

fn by_png(image: &Image, level: u8, _: &rayon::ThreadPool, file: Vec<u8>) -> Option<Vec<u8>> {
    let mut file = file;
    let mut encoder = png::Encoder::new(&mut file, image.width, image.height);
    encoder.set_color(if image.channels == 4 { png::ColorType::Rgba } else { png::ColorType::Rgb });
    encoder.set_depth(png::BitDepth::Eight);
    encoder.set_compression([png::Compression::Fastest, png::Compression::Fast, png::Compression::Balanced, png::Compression::High][level as usize]);
    let mut writer = encoder.write_header().ok()?;
    writer.write_image_data(&image.pixels).ok()?;
    writer.finish().ok()?;
    Some(file)
}
fn by_zune(image: &Image, level: u8, _: &rayon::ThreadPool, file: Vec<u8>) -> Option<Vec<u8>> {
    let mut file = file;
    let level = [PngCompression::Fastest, PngCompression::Fast, PngCompression::Balanced, PngCompression::High][level as usize];
    let options = EncoderOptions::new(image.width as usize, image.height as usize, if image.channels == 4 { ColorSpace::RGBA } else { ColorSpace::RGB }, BitDepth::Eight)
        .set_png_compression_level(level);
    zune_png::PngEncoder::new(&image.pixels, options).encode(&mut file).ok()?;
    Some(file)
}
fn by_mtpng(image: &Image, level: u8, pool: &rayon::ThreadPool, file: Vec<u8>) -> Option<Vec<u8>> {
    let mut options = mtpng::encoder::Options::new();
    options.set_thread_pool(pool).ok()?;
    options.set_compression_level([mtpng::CompressionLevel::Fast, mtpng::CompressionLevel::Default][level as usize]).ok()?;
    let mut encoder = mtpng::encoder::Encoder::new(file, &options);
    let mut header = mtpng::Header::new();
    header.set_size(image.width, image.height).ok()?;
    header.set_color(if image.channels == 4 { mtpng::ColorType::TruecolorAlpha } else { mtpng::ColorType::Truecolor }, 8).ok()?;
    encoder.write_header(&header).ok()?;
    encoder.write_image_rows(&image.pixels).ok()?;
    encoder.finish().ok()
}

fn counts() -> (u64, u64) {
    // Safe: the call fills the structure it's given.
    unsafe {
        let mut info: libc::rusage_info_v4 = std::mem::zeroed();
        libc::proc_pid_rusage(libc::getpid(), libc::RUSAGE_INFO_V4, &mut info as *mut _ as *mut libc::rusage_info_t);
        (info.ri_instructions, info.ri_cycles)
    }
}
fn is_same(image: &Image, file: &[u8]) -> bool {
    let Ok(mut reader) = png::Decoder::new(std::io::Cursor::new(file)).read_info() else { return false };
    let mut pixels = vec![0; reader.output_buffer_size().unwrap_or(0)];
    reader.next_frame(&mut pixels).is_ok() && pixels == image.pixels
}

fn main() {
    let arguments: Vec<String> = env::args().skip(1).collect();
    if arguments.len() < 2 { eprintln!("usage: encode MILLISECONDS LIST [ENCODER…]"); std::process::exit(2) }
    let budget: u128 = arguments[0].parse::<u128>().unwrap() * 1_000_000;
    let encoders: [(&str, Encode, u8, usize); 12] = [
        ("png, fastest", by_png, 0, 1), ("png, fast", by_png, 1, 1), ("png, balanced", by_png, 2, 1), ("png, high", by_png, 3, 1),
        ("zune-png, fastest", by_zune, 0, 1), ("zune-png, fast", by_zune, 1, 1), ("zune-png, balanced", by_zune, 2, 1), ("zune-png, high", by_zune, 3, 1),
        ("mtpng, fast", by_mtpng, 0, 1), ("mtpng", by_mtpng, 1, 1), ("mtpng, fast, 8 threads", by_mtpng, 0, 8), ("mtpng, 8 threads", by_mtpng, 1, 8),
    ];
    let pools: Vec<rayon::ThreadPool> = [1, 8].iter().map(|&count| rayon::ThreadPoolBuilder::new().num_threads(count).build().unwrap()).collect();
    for path in fs::read_to_string(&arguments[1]).unwrap().lines() {
        let bytes = fs::read(path).unwrap();
        let word = |at: usize| u32::from_le_bytes(bytes[at..at + 4].try_into().unwrap());
        let image = Image { pixels: bytes[12..].to_vec(), width: word(0), height: word(4), channels: word(8) as usize };
        for (name, encode, level, threads) in encoders {
            if arguments.len() > 2 && !arguments[2..].iter().any(|n| n == name) { continue }
            let pool = &pools[(threads > 1) as usize];
            let Some(mut file) = encode(&image, level, pool, Vec::new()) else { eprintln!("{name} can't encode {path}"); continue };
            let is = is_same(&image, &file);
            let size = file.len();
            let (mut best, mut rounds, mut spent) = (u128::MAX, 0, 0);
            let least_rounds = if budget == 0 { 1 } else { 5 };
            let before = counts();
            loop {
                file.clear();
                let start = Instant::now();
                file = encode(&image, level, pool, file).unwrap();
                let time = start.elapsed().as_nanos();
                best = best.min(time); spent += time; rounds += 1;
                if spent >= budget && rounds >= least_rounds { break }
            }
            let after = counts();
            println!("{name}\t{path}\t{}\t{}\t{}\t{best}\t{}\t{}\t{size}\t{}", image.width, image.height, image.pixels.len(), (after.0 - before.0) / rounds, (after.1 - before.1) / rounds,
                if is { "ok" } else { "bad" });
        }
    }
}

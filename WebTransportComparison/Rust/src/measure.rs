//! One line a measurement: name, scenario, operations, seconds, CPU seconds, instructions, cycles, peak footprint in bytes, p50 and p99 in microseconds, lost.
use std::time::Instant;

#[repr(C)]
struct Timebase { numer: u32, denom: u32 }
unsafe extern "C" { fn mach_timebase_info(info: *mut Timebase) -> i32; }

fn usage() -> libc::rusage_info_v4 {
    unsafe {
        let mut info: libc::rusage_info_v4 = std::mem::zeroed();
        libc::proc_pid_rusage(libc::getpid(), libc::RUSAGE_INFO_V4, &mut info as *mut _ as *mut _);
        info
    }
}

pub struct Measure { before: libc::rusage_info_v4, start: Instant }

impl Measure {
    pub fn start() -> Self { Measure { before: usage(), start: Instant::now() } }

    /// `until`: when the last of it happened, if that isn't now.
    pub fn end(self, name: &str, scenario: &str, operations: u64, until: Option<Instant>, trips: &mut [u32], lost: Option<u64>) {
        let seconds = (until.unwrap_or_else(Instant::now) - self.start).as_secs_f64();
        let after = usage();
        let mut base = Timebase { numer: 0, denom: 0 };
        unsafe { mach_timebase_info(&mut base) };
        let ticks = (after.ri_user_time + after.ri_system_time) - (self.before.ri_user_time + self.before.ri_system_time);
        let cpu = ticks as f64 * base.numer as f64 / base.denom as f64 / 1e9;
        trips.sort_unstable();
        // Trips are in units of 10 ns.
        let at = |p: f64| if trips.is_empty() { "-".into() } else { format!("{:.1}", trips[((trips.len() - 1) as f64 * p) as usize] as f64 / 100.0) };
        println!(
            "{name}\t{scenario}\t{operations}\t{seconds:.6}\t{cpu:.6}\t{}\t{}\t{}\t{}\t{}\t{}",
            after.ri_instructions - self.before.ri_instructions, after.ri_cycles - self.before.ri_cycles, after.ri_lifetime_max_phys_footprint,
            at(0.5), at(0.99), lost.map_or("-".into(), |l| l.to_string())
        );
    }
}

pub fn trip(since: Instant) -> u32 { (since.elapsed().as_nanos() / 10) as u32 }

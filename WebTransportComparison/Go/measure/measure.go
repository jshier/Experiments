// Package measure has what the programs share: transport settings, sockets, and a line for each measurement, as in Rust/src/measure.rs.
package measure

/*
#include <libproc.h>
#include <mach/mach_time.h>
#include <sys/resource.h>
#include <unistd.h>
static struct rusage_info_v4 usage(void) { struct rusage_info_v4 r = {0}; proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&r); return r; }
static double seconds(uint64_t ticks) { mach_timebase_info_data_t b; mach_timebase_info(&b); return (double)ticks * b.numer / b.denom / 1e9; }
*/
import "C"

import (
	"fmt"
	"net"
	"slices"
	"time"

	"github.com/quic-go/quic-go"
)

// Config is what Rust/src/lib.rs' transport() sets, where quic-go has it: its datagram queues (32 to send, 128 received) can't be set.
func Config() *quic.Config {
	return &quic.Config{
		InitialStreamReceiveWindow: 32 << 20, MaxStreamReceiveWindow: 32 << 20,
		InitialConnectionReceiveWindow: 64 << 20, MaxConnectionReceiveWindow: 64 << 20,
		MaxIncomingStreams: 10_000, MaxIncomingUniStreams: 10_000,
		EnableDatagrams: true, EnableStreamResetPartialDelivery: true,
	}
}

// Socket has 7 MB of buffers.
func Socket(address string) *net.UDPConn {
	a, err := net.ResolveUDPAddr("udp4", address)
	Must(err)
	c, err := net.ListenUDP("udp4", a)
	Must(err)
	Must(c.SetReadBuffer(7 << 20))
	Must(c.SetWriteBuffer(7 << 20))
	return c
}

func Must(err error) {
	if err != nil {
		panic(err)
	}
}

type Measure struct {
	before C.struct_rusage_info_v4
	start  time.Time
}

func Start() Measure { return Measure{C.usage(), time.Now()} }

// End prints the line. A zero `until` is now; `lost` below zero isn't told.
func (m Measure) End(name, scenario string, operations int64, until time.Time, trips []time.Duration, lost int64) {
	if until.IsZero() {
		until = time.Now()
	}
	seconds, after := until.Sub(m.start).Seconds(), C.usage()
	cpu := float64(C.seconds(after.ri_user_time + after.ri_system_time - m.before.ri_user_time - m.before.ri_system_time))
	p50, p99, l := "-", "-", "-"
	if len(trips) > 0 {
		slices.Sort(trips)
		at := func(p float64) string {
			return fmt.Sprintf("%.1f", float64(trips[int(float64(len(trips)-1)*p)].Nanoseconds())/1000)
		}
		p50, p99 = at(0.5), at(0.99)
	}
	if lost >= 0 {
		l = fmt.Sprint(lost)
	}
	fmt.Printf("%s\t%s\t%d\t%.6f\t%.6f\t%d\t%d\t%d\t%s\t%s\t%s\n", name, scenario, operations, seconds, cpu,
		uint64(after.ri_instructions-m.before.ri_instructions), uint64(after.ri_cycles-m.before.ri_cycles), uint64(after.ri_lifetime_max_phys_footprint), p50, p99, l)
}

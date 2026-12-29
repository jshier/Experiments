// webtransport-go's client: the scenarios of Rust/src/scenarios.rs, by the same command line.
package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"crypto/tls"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"os"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"comparison/measure"

	"github.com/quic-go/quic-go"
	"github.com/quic-go/webtransport-go"
)

const name = "webtransport-go"

var (
	must = measure.Must
	none = context.Background()
	url  = flag.String("url", "", "https://127.0.0.1:PORT")
	hash = flag.String("certificate-hash", "", "the certificate's SHA-256; any is trusted without it")
	// Not Go's defaults but each scenario's.
	count    = flag.Int64("count", 0, "how many; bytes for download and upload")
	size     = flag.Int("size", 0, "bytes in each")
	parallel = flag.Int("parallel", 0, "at a time")
)

func or[T comparable](value, otherwise T) T {
	if value == *new(T) {
		return otherwise
	}
	return value
}

// All sessions' connections on one socket, as quinn's endpoint has them.
var transport webtransport.Transport

var fullHandshakes atomic.Int64

func connect(path string) *webtransport.Session {
	_, s, err := transport.Dial(none, strings.TrimSuffix(*url, "/")+path, nil)
	if err != nil {
		fmt.Fprintf(os.Stderr, "%s: %v\n", path, err)
		os.Exit(1)
	}
	return s
}

func open(s *webtransport.Session) *webtransport.Stream {
	stream, err := s.OpenStreamSync(none)
	must(err)
	return stream
}

func main() {
	if len(os.Args) < 2 {
		fmt.Fprintln(os.Stderr, "wt-go SCENARIO --url https://127.0.0.1:PORT [--count N] [--size B] [--parallel P] [--certificate-hash HEX]")
		os.Exit(2)
	}
	scenario := os.Args[1]
	must(flag.CommandLine.Parse(os.Args[2:]))
	// (Without a cache no session is resumed.)
	var sessions tls.ClientSessionCache
	if scenario == "setup-resumed" {
		sessions = tls.NewLRUClientSessionCache(0)
	}
	quicTransport := &quic.Transport{Conn: measure.Socket("0.0.0.0:0")}
	transport = webtransport.Transport{
		QUICConfig: measure.Config(),
		TLSClientConfig: &tls.Config{InsecureSkipVerify: true, ClientSessionCache: sessions, VerifyConnection: func(state tls.ConnectionState) error {
			if !state.DidResume {
				fullHandshakes.Add(1)
			}
			if sum := sha256.Sum256(state.PeerCertificates[0].Raw); *hash != "" && hex.EncodeToString(sum[:]) != strings.ToLower(*hash) {
				return errors.New("another certificate")
			}
			return nil
		}},
		DialAddr: func(ctx context.Context, address string, tlsConfig *tls.Config, config *quic.Config) (*quic.Conn, error) {
			a, err := net.ResolveUDPAddr("udp4", address)
			if err != nil {
				return nil, err
			}
			tlsConfig.ServerName = strings.Split(address, ":")[0]
			return quicTransport.DialEarly(ctx, a, tlsConfig, config)
		},
	}
	run(scenario)
}

func run(scenario string) {
	switch scenario {
	case "echo":
		check(connect("/echo"))
	case "setup", "setup-resumed":
		n := or(*count, 200)
		for range max(1, min(n/10, 20)) {
			connect("/echo").CloseWithError(0, "")
		}
		trips := make([]time.Duration, 0, n)
		m := measure.Start()
		for range n {
			since := time.Now()
			s := connect("/echo")
			trips = append(trips, time.Since(since))
			s.CloseWithError(0, "")
		}
		m.End(name, scenario, n, time.Time{}, trips, -1)
		fmt.Fprintf(os.Stderr, "full handshakes: %d\n", fullHandshakes.Load())
	case "datagram-trip":
		n, b := or(*count, 10_000), or(*size, 32)
		s := connect("/echo")
		datagramTrips(s, 0, n/10, b)
		m := measure.Start()
		trips, lost := datagramTrips(s, n, n, b)
		m.End(name, scenario, n, time.Time{}, trips, lost)
	case "stream-trip":
		n, payload := or(*count, 10_000), bytes.Repeat([]byte{0x61}, or(*size, 32))
		s, room := connect("/echo"), make([]byte, 4<<10)
		for range n / 10 {
			exchange(s, payload, room)
		}
		trips := make([]time.Duration, 0, n)
		m := measure.Start()
		for range n {
			since := time.Now()
			exchange(s, payload, room)
			trips = append(trips, time.Since(since))
		}
		m.End(name, scenario, n, time.Time{}, trips, -1)
	case "message-trip":
		n, payload := or(*count, 10_000), bytes.Repeat([]byte{0x61}, or(*size, 32))
		stream, back := open(connect("/echo")), make([]byte, len(payload))
		trip := func() {
			_, err := stream.Write(payload)
			must(err)
			_, err = io.ReadFull(stream, back)
			must(err)
		}
		for range n / 10 {
			trip()
		}
		trips := make([]time.Duration, 0, n)
		m := measure.Start()
		for range n {
			since := time.Now()
			trip()
			trips = append(trips, time.Since(since))
		}
		m.End(name, scenario, n, time.Time{}, trips, -1)
	case "streams":
		n, b, p := or(*count, 20_000), or(*size, 1024), or(*parallel, 100)
		s := connect("/echo")
		streams(s, n/10, b, p)
		m := measure.Start()
		streams(s, n, b, p)
		m.End(name, scenario, n, time.Time{}, nil, -1)
	case "download", "upload":
		n, p := or(*count, 256<<20), int64(or(*parallel, 1))
		path := map[string]string{"download": "/source", "upload": "/sink"}[scenario]
		s := connect(path)
		transfer(s, scenario == "download", n/8, p)
		m := measure.Start()
		transfer(s, scenario == "download", n, p)
		m.End(name, fmt.Sprintf("%s-%d", scenario, p), n/p*p, time.Time{}, nil, -1)
	case "datagrams-in":
		n, b := or(*count, 100_000), or(*size, 1000)
		s := connect("/datagram-source")
		datagramsIn(s, n/10, b)
		m := measure.Start()
		got, last := datagramsIn(s, n, b)
		m.End(name, scenario, got, last, nil, n-got)
	case "datagrams-out":
		n, b := or(*count, 100_000), or(*size, 1000)
		s := connect("/datagram-sink")
		before, _ := datagramsOut(s, n/10, b, n/10)
		m := measure.Start()
		after, last := datagramsOut(s, n, b, before+n)
		m.End(name, scenario, after-before, last, nil, max(0, n-(after-before)))
	default:
		fmt.Fprintln(os.Stderr, "no scenario", scenario)
		os.Exit(2)
	}
}

// Whether it works at all: a stream and a datagram, back as they were.
func check(s *webtransport.Session) {
	stream := open(s)
	_, err := stream.Write([]byte("hello"))
	must(err)
	must(stream.Close())
	back, err := io.ReadAll(stream)
	must(err)
	must(s.SendDatagram([]byte("datagram")))
	ctx, cancel := context.WithTimeout(none, time.Second)
	defer cancel()
	d, _ := s.ReceiveDatagram(ctx)
	told := func(ok bool, otherwise string) string {
		if ok {
			return "ok"
		}
		return otherwise
	}
	fmt.Printf("%s\techo\tstream %s\tdatagram %s\n", name, told(string(back) == "hello", "WRONG"), told(string(d) == "datagram", "LOST"))
}

func exchange(s *webtransport.Session, payload, room []byte) {
	stream := open(s)
	_, err := stream.Write(payload)
	must(err)
	must(stream.Close())
	for total := 0; ; {
		n, err := stream.Read(room)
		total += n
		if err == io.EOF && total == len(payload) {
			return
		}
		must(err)
	}
}

func datagramTrips(s *webtransport.Session, first, count int64, size int) (trips []time.Duration, lost int64) {
	trips = make([]time.Duration, 0, count)
	for i := first; i < first+count; i++ {
		d := bytes.Repeat([]byte{0x61}, size)
		binary.BigEndian.PutUint64(d, uint64(i))
		since := time.Now()
		for back := false; !back; {
			must(s.SendDatagram(d))
			ctx, cancel := context.WithTimeout(none, 100*time.Millisecond)
			for !back {
				b, err := s.ReceiveDatagram(ctx)
				if errors.Is(err, context.DeadlineExceeded) {
					lost++
					break
				}
				must(err)
				// One that was believed lost may come after all.
				back = binary.BigEndian.Uint64(b) == uint64(i)
			}
			cancel()
		}
		trips = append(trips, time.Since(since))
	}
	return trips, lost
}

func streams(s *webtransport.Session, count int64, size, parallel int) {
	var started atomic.Int64
	var group sync.WaitGroup
	payload := bytes.Repeat([]byte{0x61}, size)
	for range parallel {
		group.Go(func() {
			room := make([]byte, 4<<10)
			for started.Add(1) <= count {
				exchange(s, payload, room)
			}
		})
	}
	group.Wait()
}

func transfer(s *webtransport.Session, down bool, count, parallel int64) {
	share, chunk := count/parallel, bytes.Repeat([]byte{0x61}, 64<<10)
	var group sync.WaitGroup
	for range parallel {
		group.Go(func() {
			stream := open(s)
			if down {
				_, err := stream.Write(binary.BigEndian.AppendUint64(nil, uint64(share)))
				must(err)
				must(stream.Close())
				room, total := make([]byte, 64<<10), int64(0)
				for {
					n, err := stream.Read(room)
					total += int64(n)
					if err == io.EOF && total == share {
						return
					}
					must(err)
				}
			}
			for left := share; left > 0; {
				n, err := stream.Write(chunk[:min(left, int64(len(chunk)))])
				must(err)
				left -= int64(n)
			}
			must(stream.Close())
			if told := number(stream); told != share {
				panic(fmt.Sprint(told, " of ", share))
			}
		})
	}
	group.Wait()
}

func number(from io.Reader) int64 {
	b := make([]byte, 8)
	_, err := io.ReadFull(from, b)
	must(err)
	return int64(binary.BigEndian.Uint64(b))
}

// Those that came, and when the last did: over when the server has ended its stream and none came for 50 ms.
func datagramsIn(s *webtransport.Session, count int64, size int) (got int64, last time.Time) {
	stream := open(s)
	_, err := stream.Write(binary.BigEndian.AppendUint64(binary.BigEndian.AppendUint64(nil, uint64(count)), uint64(size)))
	must(err)
	must(stream.Close())
	var ended atomic.Bool
	go func() { io.Copy(io.Discard, stream); ended.Store(true) }()
	// One deadline looked after by a timer, not a context for each.
	ctx, cancel := context.WithCancel(none)
	defer cancel()
	var seen atomic.Int64
	go func() {
		for before := int64(-1); ; {
			time.Sleep(50 * time.Millisecond)
			now := seen.Load()
			if ended.Load() && now == before {
				cancel()
				return
			}
			before = now
		}
	}()
	last = time.Now()
	for got < count {
		d, err := s.ReceiveDatagram(ctx)
		if err != nil {
			break
		}
		if len(d) != size {
			continue
		}
		got++
		seen.Store(got)
		if got%64 == 0 || got == count {
			last = time.Now()
		}
	}
	return got, last
}

// The server's count once all are there (`whole`) or it hasn't grown for 100 ms, and when it was first told.
func datagramsOut(s *webtransport.Session, count int64, size int, whole int64) (told int64, at time.Time) {
	d := bytes.Repeat([]byte{0x61}, size)
	for range count {
		must(s.SendDatagram(d))
	}
	at = time.Now()
	for told < whole && time.Since(at) < 100*time.Millisecond {
		stream := open(s)
		must(stream.Close())
		n := number(stream)
		if n != told {
			told, at = n, time.Now()
		}
		if told < whole {
			time.Sleep(5 * time.Millisecond)
		}
	}
	return told, at
}

// wt-server-go [--log] PORT CERTIFICATE [SERVERS]: every path of README.md on 127.0.0.1:PORT, and on as many ports after it as there are to be SERVERS (1), by webtransport-go. CERTIFICATE is written: a line with its SHA-256, then the PEM.
// --log tells each client's SETTINGS and headers.
package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/binary"
	"encoding/pem"
	"flag"
	"fmt"
	"io"
	"log"
	"math/big"
	"net"
	"net/http"
	"os"
	"strconv"
	"sync/atomic"
	"time"

	"comparison/measure"

	"github.com/quic-go/quic-go/http3"
	"github.com/quic-go/webtransport-go"
)

var must = measure.Must

// Chrome's rule for `serverCertificateHashes`: ECDSA P-256, valid for less than 14 days.
func certificate(file string) tls.Certificate {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	must(err)
	serial, err := rand.Int(rand.Reader, new(big.Int).Lsh(big.NewInt(1), 100))
	must(err)
	template := x509.Certificate{
		SerialNumber: serial, Subject: pkix.Name{CommonName: "webtransport comparison"},
		NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(10 * 24 * time.Hour),
		KeyUsage: x509.KeyUsageDigitalSignature, ExtKeyUsage: []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		DNSNames: []string{"localhost"}, IPAddresses: []net.IP{net.IPv4(127, 0, 0, 1)},
	}
	der, err := x509.CreateCertificate(rand.Reader, &template, &template, &key.PublicKey, key)
	must(err)
	text := fmt.Appendf(nil, "%x\n%s", sha256.Sum256(der), pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}))
	must(os.WriteFile(file+".new", text, 0o644))
	must(os.Rename(file+".new", file))
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}
}

func main() {
	logs := flag.Bool("log", false, "tell each client's SETTINGS and headers")
	flag.Parse()
	if flag.NArg() < 2 {
		fmt.Fprintln(os.Stderr, "wt-server-go [--log] PORT CERTIFICATE [SERVERS]")
		os.Exit(2)
	}
	if !*logs {
		log.SetOutput(io.Discard)
	}
	port, err := strconv.Atoi(flag.Arg(0))
	must(err)
	servers := 1
	if flag.NArg() > 2 {
		servers, err = strconv.Atoi(flag.Arg(2))
		must(err)
	}
	var sockets []*net.UDPConn
	for i := range servers {
		sockets = append(sockets, measure.Socket(fmt.Sprint("127.0.0.1:", port+i)))
	}
	mux := http.NewServeMux()
	server := webtransport.Server{
		H3: &http3.Server{
			Handler:    mux,
			QUICConfig: measure.Config(),
			TLSConfig: http3.ConfigureTLSConfig(&tls.Config{
				Certificates: []tls.Certificate{certificate(flag.Arg(1))},
				// As the Rust server's: X25519 for all, and AES-128-GCM, which Go chooses by itself where the CPU has AES (it can't be told for TLS 1.3).
				CurvePreferences: []tls.CurveID{tls.X25519},
				VerifyConnection: func(state tls.ConnectionState) error {
					if state.CipherSuite != tls.TLS_AES_128_GCM_SHA256 {
						fmt.Fprintf(os.Stderr, "another suite: %s\n", tls.CipherSuiteName(state.CipherSuite))
						os.Exit(1)
					}
					log.Printf("%s, %v, resumed %v", tls.CipherSuiteName(state.CipherSuite), state.CurveID, state.DidResume)
					return nil
				},
			}),
		},
		// Chrome's page comes from another port.
		CheckOrigin: func(*http.Request) bool { return true },
	}
	for path, serve := range map[string]func(*webtransport.Session){
		"/echo": echo, "/source": source, "/sink": sink, "/datagram-source": datagramSource, "/datagram-sink": datagramSink, "/reset": reset,
		"/close": func(s *webtransport.Session) { s.CloseWithError(4242, "goodbye") },
	} {
		mux.HandleFunc(path, func(w http.ResponseWriter, r *http.Request) {
			if *logs {
				if s, ok := w.(http3.Settingser); ok {
					<-s.ReceivedSettings()
					log.Printf("%s %s, protocol %s, headers %v, SETTINGS: datagrams %v, extended CONNECT %v, others %#x", r.Method, r.URL, r.Proto, r.Header, s.Settings().EnableDatagrams, s.Settings().EnableExtendedConnect, s.Settings().Other)
				}
			}
			session, err := server.Upgrade(w, r)
			if err != nil {
				log.Printf("refused: %v", err)
				w.WriteHeader(http.StatusInternalServerError)
				return
			}
			go serve(session)
		})
	}
	// (/refuse, and whatever else there isn't, is a 404 by the mux.)
	fmt.Println("ready")
	for _, socket := range sockets[1:] {
		go func() { must(server.Serve(socket)) }()
	}
	must(server.Serve(sockets[0]))
}

var none = context.Background()

func each(s *webtransport.Session, serve func(*webtransport.Stream) error) {
	for {
		stream, err := s.AcceptStream(none)
		if err != nil {
			return
		}
		go func() {
			if err := serve(stream); err != nil {
				log.Printf("stream: %v", err)
				stream.CancelRead(1)
				stream.CancelWrite(1)
			}
		}()
	}
}

// What's read is what's there, up to 64 KB (32 KB is what io.Copy would take).
func pump(to io.WriteCloser, from io.Reader, room int) error {
	if _, err := io.CopyBuffer(struct{ io.Writer }{to}, struct{ io.Reader }{from}, make([]byte, room)); err != nil {
		return err
	}
	return to.Close()
}

func echo(s *webtransport.Session) {
	go func() {
		for {
			d, err := s.ReceiveDatagram(none)
			if err != nil {
				return
			}
			s.SendDatagram(d)
		}
	}()
	go func() {
		for {
			from, err := s.AcceptUniStream(none)
			if err != nil {
				return
			}
			go func() {
				if to, err := s.OpenUniStreamSync(none); err == nil {
					pump(to, from, 4<<10)
				}
			}()
		}
	}()
	each(s, func(stream *webtransport.Stream) error { return pump(stream, stream, 4<<10) })
}

// The request, read to its end.
func numbers(from io.Reader, count int) ([]uint64, error) {
	b, n := make([]byte, 8*count), make([]uint64, count)
	_, err := io.ReadFull(from, b)
	if err == nil {
		_, err = drain(from)
	}
	for i := range n {
		n[i] = binary.BigEndian.Uint64(b[8*i:])
	}
	return n, err
}

func answer(stream *webtransport.Stream, n uint64) error {
	if _, err := stream.Write(binary.BigEndian.AppendUint64(nil, n)); err != nil {
		return err
	}
	return stream.Close()
}

func source(s *webtransport.Session) {
	chunk := bytes.Repeat([]byte{0x61}, 64<<10)
	each(s, func(stream *webtransport.Stream) error {
		n, err := numbers(stream, 1)
		if err != nil {
			return err
		}
		for left := n[0]; left > 0; {
			w, err := stream.Write(chunk[:min(left, uint64(len(chunk)))])
			if err != nil {
				return err
			}
			left -= uint64(w)
		}
		return stream.Close()
	})
}

func drain(from io.Reader) (uint64, error) {
	n, err := io.CopyBuffer(struct{ io.Writer }{io.Discard}, struct{ io.Reader }{from}, make([]byte, 64<<10))
	return uint64(n), err
}

func sink(s *webtransport.Session) {
	go func() {
		for {
			from, err := s.AcceptUniStream(none)
			if err != nil {
				return
			}
			go drain(from)
		}
	}()
	each(s, func(stream *webtransport.Stream) error {
		n, err := drain(stream)
		if err != nil {
			return err
		}
		return answer(stream, n)
	})
}

func datagramSource(s *webtransport.Session) {
	each(s, func(stream *webtransport.Stream) error {
		n, err := numbers(stream, 2)
		if err != nil {
			return err
		}
		d := bytes.Repeat([]byte{0x61}, int(n[1]))
		for range n[0] {
			// (Waits while 32 wait.)
			if err := s.SendDatagram(d); err != nil {
				return err
			}
		}
		return stream.Close()
	})
}

func datagramSink(s *webtransport.Session) {
	var count atomic.Uint64
	go func() {
		for {
			if _, err := s.ReceiveDatagram(none); err != nil {
				return
			}
			count.Add(1)
		}
	}()
	each(s, func(stream *webtransport.Stream) error {
		if _, err := drain(stream); err != nil {
			return err
		}
		return answer(stream, count.Load())
	})
}

func reset(s *webtransport.Session) {
	each(s, func(stream *webtransport.Stream) error {
		first := make([]byte, 5)
		if _, err := io.ReadFull(stream, first); err != nil {
			return err
		}
		if _, err := stream.Write(first); err != nil {
			return err
		}
		// Only the stream's header is reliable in webtransport-go's reset: time for the client to read, as in the Rust server.
		time.Sleep(50 * time.Millisecond)
		stream.CancelWrite(7)
		stream.CancelRead(9)
		return nil
	})
}

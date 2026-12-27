// wt-probe: what a peer really sends, byte for byte: its transport parameters and SETTINGS.
//
//	wt-probe server PORT CERTIFICATE   tells of each client that connects (and serves it nothing)
//	wt-probe client HOST:PORT          tells of a server
//
// The parameters are printed by quic-go's own parser, one line of which `probe` in the folder above adds at build time (go build -overlay).
package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"crypto/x509"
	"encoding/pem"
	"fmt"
	"io"
	"math/big"
	"net"
	"os"
	"time"

	"comparison/measure"

	"github.com/quic-go/quic-go"
	"github.com/quic-go/quic-go/quicvarint"
)

var must = measure.Must

var names = map[uint64]string{
	0x1: "QPACK_MAX_TABLE_CAPACITY", 0x6: "MAX_FIELD_SECTION_SIZE", 0x7: "QPACK_BLOCKED_STREAMS", 0x8: "ENABLE_CONNECT_PROTOCOL", 0x33: "H3_DATAGRAM", 0xffd277: "H3_DATAGRAM (draft 04)",
	0x2b603742: "ENABLE_WEBTRANSPORT (drafts to 06)", 0x2b603743: "WEBTRANSPORT_MAX_SESSIONS (drafts to 06)", 0xc671706a: "WEBTRANSPORT_MAX_SESSIONS (07 to 13)", 0x14e9cd29: "WT_MAX_SESSIONS (14)",
	0x2c7cf000: "WT_ENABLED (15, 16)", 0x20b8933b: "WT_ENABLED (17)", 0x2b61: "WT_INITIAL_MAX_DATA", 0x2b64: "WT_INITIAL_MAX_STREAMS_UNI", 0x2b65: "WT_INITIAL_MAX_STREAMS_BIDI",
}

func settings(c *quic.Conn) {
	for {
		s, err := c.AcceptUniStream(context.Background())
		if err != nil {
			fmt.Println("connection:", err)
			return
		}
		go func() {
			r := quicvarint.NewReader(s)
			kind, err := quicvarint.Read(r)
			if err != nil || kind != 0 {
				fmt.Printf("  one-way stream of type %#x\n", kind)
				return
			}
			for {
				frame, err := quicvarint.Read(r)
				if err != nil {
					return
				}
				length, err := quicvarint.Read(r)
				if err != nil {
					return
				}
				body := make([]byte, length)
				if _, err := io.ReadFull(r, body); err != nil {
					return
				}
				if frame != 4 {
					fmt.Printf("  control frame %#x, %d bytes\n", frame, length)
					continue
				}
				fmt.Printf("  SETTINGS, %d bytes: %x\n", length, body)
				for len(body) > 0 {
					id, n, err := quicvarint.Parse(body)
					must(err)
					value, m, err := quicvarint.Parse(body[n:])
					must(err)
					body = body[n+m:]
					name := names[id]
					if name == "" && (id-0x21)%0x1f == 0 {
						name = "(grease)"
					}
					fmt.Printf("    %#x = %d  %s\n", id, value, name)
				}
			}
		}()
	}
}

// The control stream with everybody's settings, so that a client goes on to its CONNECT.
func own(c *quic.Conn) {
	s, err := c.OpenUniStream()
	must(err)
	var body []byte
	for _, p := range [][2]uint64{{0x8, 1}, {0x33, 1}, {0xffd277, 1}, {0x2b603742, 1}, {0x2b603743, 1}, {0xc671706a, 1}, {0x14e9cd29, 1}, {0x2c7cf000, 1}, {0x20b8933b, 1}} {
		body = quicvarint.Append(quicvarint.Append(body, p[0]), p[1])
	}
	b := append(quicvarint.Append([]byte{0, 4}, uint64(len(body))), body...)
	_, err = s.Write(b)
	must(err)
}

func main() {
	if len(os.Args) == 4 && os.Args[1] == "server" {
		key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
		must(err)
		t := x509.Certificate{SerialNumber: big.NewInt(time.Now().UnixNano()), NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(240 * time.Hour), DNSNames: []string{"localhost"}, IPAddresses: []net.IP{net.IPv4(127, 0, 0, 1)}}
		der, err := x509.CreateCertificate(rand.Reader, &t, &t, &key.PublicKey, key)
		must(err)
		must(os.WriteFile(os.Args[3], fmt.Appendf(nil, "%x\n%s", sha256.Sum256(der), pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der})), 0o644))
		l, err := quic.ListenAddr("127.0.0.1:"+os.Args[2], &tls.Config{Certificates: []tls.Certificate{{Certificate: [][]byte{der}, PrivateKey: key}}, NextProtos: []string{"h3"}}, measure.Config())
		must(err)
		fmt.Println("ready")
		for {
			c, err := l.Accept(context.Background())
			must(err)
			fmt.Println("a client, TLS group", c.ConnectionState().TLS.CurveID, "suite", tls.CipherSuiteName(c.ConnectionState().TLS.CipherSuite))
			own(c)
			go settings(c)
			go func() {
				s, err := c.AcceptStream(context.Background())
				if err != nil {
					return
				}
				time.Sleep(50 * time.Millisecond)
				b := make([]byte, 4096)
				n, _ := s.Read(b)
				fmt.Printf("  first two-way stream: %x\n", b[:n])
			}()
		}
	}
	if len(os.Args) != 3 || os.Args[1] != "client" {
		fmt.Fprintln(os.Stderr, "wt-probe server PORT CERTIFICATE | wt-probe client HOST:PORT")
		os.Exit(2)
	}
	c, err := quic.DialAddr(context.Background(), os.Args[2], &tls.Config{InsecureSkipVerify: true, NextProtos: []string{"h3"}}, measure.Config())
	must(err)
	fmt.Println("a server, TLS group", c.ConnectionState().TLS.CurveID, "suite", tls.CipherSuiteName(c.ConnectionState().TLS.CipherSuite))
	own(c)
	go settings(c)
	time.Sleep(500 * time.Millisecond)
	c.CloseWithError(0x100, "")
}

// Plain WireGuard tunnel for Oppi. build-tailscalekit.sh copies this file into
// the pinned libtailscale checkout as wireguard.go and declares its C entries
// in the headers with tailscalekit-wireguard.patch. It shares the c-archive's
// Go runtime with tsnet; it does not touch any tsnet.Server.
//
// A tunnel is a userspace wireguard-go device on a private gVisor netstack.
// No tun device, no Network Extension: its only way in is a SOCKS5 proxy on
// 127.0.0.1 (username "tsnet", like tailscale_loopback, and a random
// per-tunnel password) and tailscale_wg_dial. Both reach IP literals only;
// there is no DNS inside the tunnel.
//
// Config JSON taken by tailscale_wg_start (keys are base64, as in wg-quick):
//
//	{
//	  "private_key": "<base64>",
//	  "addresses":   ["10.66.0.2/32", "fd00::2/128"],  // CIDR or bare IP
//	  "mtu":         1420,                             // optional, default 1420
//	  "peers": [{
//	    "public_key":           "<base64>",
//	    "preshared_key":        "<base64>",            // optional
//	    "endpoint":             "203.0.113.7:51820",   // optional; host names are resolved once at start
//	    "allowed_ips":          ["10.66.0.0/24"],
//	    "persistent_keepalive": 25                     // optional, seconds
//	  }]
//	}
//
// A panic in this file ends the whole process, tsnet included (one runtime).

package main

//#include <errno.h>
//#include <stddef.h>
import "C"

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"net"
	"net/netip"
	"os"
	"strings"
	"sync"
	"syscall"
	"unsafe"

	wgconn "github.com/tailscale/wireguard-go/conn"
	"github.com/tailscale/wireguard-go/device"
	"github.com/tailscale/wireguard-go/tun"
	"gvisor.dev/gvisor/pkg/buffer"
	"gvisor.dev/gvisor/pkg/tcpip"
	"gvisor.dev/gvisor/pkg/tcpip/adapters/gonet"
	"gvisor.dev/gvisor/pkg/tcpip/header"
	"gvisor.dev/gvisor/pkg/tcpip/link/channel"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv4"
	"gvisor.dev/gvisor/pkg/tcpip/network/ipv6"
	"gvisor.dev/gvisor/pkg/tcpip/stack"
	"gvisor.dev/gvisor/pkg/tcpip/transport/tcp"
	"tailscale.com/net/socks5"
)

type wgConfig struct {
	PrivateKey string         `json:"private_key"`
	Addresses  []string       `json:"addresses"`
	MTU        int            `json:"mtu"`
	Peers      []wgPeerConfig `json:"peers"`
}

type wgPeerConfig struct {
	PublicKey           string   `json:"public_key"`
	PresharedKey        string   `json:"preshared_key"`
	Endpoint            string   `json:"endpoint"`
	AllowedIPs          []string `json:"allowed_ips"`
	PersistentKeepalive int      `json:"persistent_keepalive"`
}

const wgSOCKSUser = "tsnet"

type wgTunnel struct {
	dev   *device.Device
	stack *stack.Stack
	ln    net.Listener
}

var wgTunnels struct {
	mu   sync.Mutex
	next C.int
	m    map[C.int]*wgTunnel
}

// wgKeyHex turns a wg-quick base64 key into the hex form uapi takes.
func wgKeyHex(name, b64 string) (string, error) {
	key, err := base64.StdEncoding.DecodeString(strings.TrimSpace(b64))
	if err != nil || len(key) != 32 {
		return "", fmt.Errorf("%s is not a 32-byte base64 WireGuard key", name)
	}
	return hex.EncodeToString(key), nil
}

// wgUAPI checks cfg and returns its tunnel addresses and uapi set operation.
func wgUAPI(cfg *wgConfig) ([]netip.Addr, string, error) {
	var addrs []netip.Addr
	for _, s := range cfg.Addresses {
		s = strings.TrimSpace(s)
		addr, err := netip.ParseAddr(s)
		if err != nil {
			p, perr := netip.ParsePrefix(s)
			if perr != nil {
				return nil, "", fmt.Errorf("address %q is not an IP or CIDR", s)
			}
			addr = p.Addr()
		}
		addrs = append(addrs, addr)
	}
	if len(addrs) == 0 {
		return nil, "", errors.New("config has no addresses")
	}
	if len(cfg.Peers) == 0 {
		return nil, "", errors.New("config has no peers")
	}
	privHex, err := wgKeyHex("private_key", cfg.PrivateKey)
	if err != nil {
		return nil, "", err
	}
	var b strings.Builder
	fmt.Fprintf(&b, "private_key=%s\nlisten_port=0\nreplace_peers=true\n", privHex)
	for i, p := range cfg.Peers {
		pub, err := wgKeyHex(fmt.Sprintf("peers[%d].public_key", i), p.PublicKey)
		if err != nil {
			return nil, "", err
		}
		fmt.Fprintf(&b, "public_key=%s\n", pub)
		if p.PresharedKey != "" {
			psk, err := wgKeyHex(fmt.Sprintf("peers[%d].preshared_key", i), p.PresharedKey)
			if err != nil {
				return nil, "", err
			}
			fmt.Fprintf(&b, "preshared_key=%s\n", psk)
		}
		if p.Endpoint != "" {
			ua, err := net.ResolveUDPAddr("udp", p.Endpoint)
			if err != nil {
				return nil, "", fmt.Errorf("peers[%d].endpoint: %w", i, err)
			}
			ap := ua.AddrPort()
			fmt.Fprintf(&b, "endpoint=%s\n", netip.AddrPortFrom(ap.Addr().Unmap(), ap.Port()))
		}
		if p.PersistentKeepalive > 0 {
			fmt.Fprintf(&b, "persistent_keepalive_interval=%d\n", p.PersistentKeepalive)
		}
		b.WriteString("replace_allowed_ips=true\n")
		for _, s := range p.AllowedIPs {
			pfx, err := netip.ParsePrefix(strings.TrimSpace(s))
			if err != nil {
				return nil, "", fmt.Errorf("peers[%d].allowed_ips: %q is not a CIDR", i, s)
			}
			fmt.Fprintf(&b, "allowed_ip=%s\n", pfx.Masked())
		}
	}
	return addrs, b.String(), nil
}

func wgStart(configJSON string) (*wgTunnel, string, string, error) {
	var cfg wgConfig
	if err := json.Unmarshal([]byte(configJSON), &cfg); err != nil {
		return nil, "", "", fmt.Errorf("config: %w", err)
	}
	addrs, uapi, err := wgUAPI(&cfg)
	if err != nil {
		return nil, "", "", fmt.Errorf("config: %w", err)
	}
	mtu := cfg.MTU
	if mtu == 0 {
		mtu = 1420
	}
	if mtu < 576 || mtu > 65535 {
		return nil, "", "", fmt.Errorf("config: mtu %d out of range", mtu)
	}
	nt, err := newWGNetTUN(addrs, mtu)
	if err != nil {
		return nil, "", "", err
	}
	dev := device.NewDevice(nt, wgconn.NewDefaultBind(), device.NewLogger(device.LogLevelError, "wireguard: "))
	if err := dev.IpcSet(uapi); err != nil {
		dev.Close()
		return nil, "", "", fmt.Errorf("wireguard config: %w", err)
	}
	if err := dev.Up(); err != nil {
		dev.Close()
		return nil, "", "", fmt.Errorf("wireguard up: %w", err)
	}
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		dev.Close()
		return nil, "", "", err
	}
	var raw [16]byte
	rand.Read(raw[:])
	cred := hex.EncodeToString(raw[:])
	t := &wgTunnel{dev: dev, stack: nt.stack, ln: ln}
	srv := &socks5.Server{
		Logf:     log.New(os.Stderr, "wireguard socks5: ", log.LstdFlags).Printf,
		Username: wgSOCKSUser,
		Password: cred,
		Dialer: func(ctx context.Context, network, addr string) (net.Conn, error) {
			if network != "tcp" {
				return nil, fmt.Errorf("wireguard proxy: %s is not supported", network)
			}
			return t.dial(ctx, addr)
		},
	}
	go srv.Serve(ln)
	return t, ln.Addr().String(), cred, nil
}

// dial opens a TCP connection through the tunnel to an IP-literal "ip:port".
func (t *wgTunnel) dial(ctx context.Context, addr string) (net.Conn, error) {
	ap, err := netip.ParseAddrPort(addr)
	if err != nil {
		return nil, fmt.Errorf("wireguard dial: %q is not an IP:port (names are not resolved in the tunnel)", addr)
	}
	ap = netip.AddrPortFrom(ap.Addr().Unmap(), ap.Port())
	proto := ipv4.ProtocolNumber
	if ap.Addr().Is6() {
		proto = ipv6.ProtocolNumber
	}
	fa := tcpip.FullAddress{NIC: 1, Addr: tcpip.AddrFromSlice(ap.Addr().AsSlice()), Port: ap.Port()}
	c, err := gonet.DialContextTCP(ctx, t.stack, fa, proto)
	if err != nil {
		return nil, err
	}
	return c, nil
}

func (t *wgTunnel) stop() {
	t.ln.Close()
	// Closing the device closes the netstack below, which resets every open
	// tunnel connection, so SOCKS and dialed sockets end too.
	t.dev.Close()
}

// Portions derived from wireguard-go tun/netstack (commit 417aef361226),
// Copyright (C) 2017-2023 WireGuard LLC. SPDX-License-Identifier: MIT
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to
// deal in the Software without restriction, including without limitation the
// rights to use, copy, modify, merge, publish, distribute, sublicense, and/or
// sell copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in
// all copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING
// FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS
// IN THE SOFTWARE.

// wgNetTUN is wireguard-go's tun.Device over a gVisor channel endpoint. It
// follows wireguard-go's tun/netstack, which does not compile against the
// gVisor version tailscale.com pins, trimmed to what the tunnel uses.
type wgNetTUN struct {
	ep        *channel.Endpoint
	stack     *stack.Stack
	events    chan tun.Event
	mtu       int
	ctx       context.Context
	cancel    context.CancelFunc
	closeOnce sync.Once
}

func newWGNetTUN(addrs []netip.Addr, mtu int) (*wgNetTUN, error) {
	s := stack.New(stack.Options{
		NetworkProtocols:   []stack.NetworkProtocolFactory{ipv4.NewProtocol, ipv6.NewProtocol},
		TransportProtocols: []stack.TransportProtocolFactory{tcp.NewProtocol},
		HandleLocal:        true,
	})
	ctx, cancel := context.WithCancel(context.Background())
	t := &wgNetTUN{
		ep:     channel.New(1024, uint32(mtu), ""),
		stack:  s,
		events: make(chan tun.Event, 1),
		mtu:    mtu,
		ctx:    ctx,
		cancel: cancel,
	}
	sack := tcpip.TCPSACKEnabled(true)
	if err := s.SetTransportProtocolOption(tcp.ProtocolNumber, &sack); err != nil {
		t.Close()
		return nil, fmt.Errorf("netstack: enable SACK: %v", err)
	}
	if err := s.CreateNIC(1, t.ep); err != nil {
		t.Close()
		return nil, fmt.Errorf("netstack: CreateNIC: %v", err)
	}
	var has4, has6 bool
	for _, ip := range addrs {
		proto := ipv4.ProtocolNumber
		if ip.Is6() {
			proto = ipv6.ProtocolNumber
			has6 = true
		} else {
			has4 = true
		}
		pa := tcpip.ProtocolAddress{Protocol: proto, AddressWithPrefix: tcpip.AddrFromSlice(ip.AsSlice()).WithPrefix()}
		if err := s.AddProtocolAddress(1, pa, stack.AddressProperties{}); err != nil {
			t.Close()
			return nil, fmt.Errorf("netstack: address %v: %v", ip, err)
		}
	}
	if has4 {
		s.AddRoute(tcpip.Route{Destination: header.IPv4EmptySubnet, NIC: 1})
	}
	if has6 {
		s.AddRoute(tcpip.Route{Destination: header.IPv6EmptySubnet, NIC: 1})
	}
	t.events <- tun.EventUp
	return t, nil
}

func (t *wgNetTUN) Name() (string, error)    { return "oppi-wg", nil }
func (t *wgNetTUN) File() *os.File           { return nil }
func (t *wgNetTUN) Events() <-chan tun.Event { return t.events }
func (t *wgNetTUN) MTU() (int, error)        { return t.mtu, nil }
func (t *wgNetTUN) BatchSize() int           { return 1 }

// Read hands wireguard-go one packet the netstack sent.
func (t *wgNetTUN) Read(slab []byte, packets []tun.ReadPacket) (int, error) {
	pkt := t.ep.ReadContext(t.ctx)
	if pkt == nil {
		return 0, os.ErrClosed
	}
	view := pkt.ToView()
	pkt.DecRef()
	defer view.Release()
	n, err := view.Read(slab[tun.ReadPacketSpacing : len(slab)-tun.ReadPacketSpacing])
	if err != nil {
		return 0, err
	}
	packets[0] = tun.ReadPacket{Offset: tun.ReadPacketSpacing, Size: n}
	return 1, nil
}

// Write hands decrypted packets to the netstack.
func (t *wgNetTUN) Write(bufs [][]byte, offset int) (int, error) {
	for _, b := range bufs {
		packet := b[offset:]
		if len(packet) == 0 {
			continue
		}
		var proto tcpip.NetworkProtocolNumber
		switch packet[0] >> 4 {
		case 4:
			proto = header.IPv4ProtocolNumber
		case 6:
			proto = header.IPv6ProtocolNumber
		default:
			return 0, syscall.EAFNOSUPPORT
		}
		pkb := stack.NewPacketBuffer(stack.PacketBufferOptions{Payload: buffer.MakeWithData(packet)})
		t.ep.InjectInbound(proto, pkb)
		pkb.DecRef()
	}
	return len(bufs), nil
}

func (t *wgNetTUN) Close() error {
	t.closeOnce.Do(func() {
		t.cancel()
		t.stack.Close()
		t.ep.Close()
		close(t.events)
	})
	return nil
}

func wgWriteCString(dst *C.char, dstLen C.size_t, s string) {
	if dst == nil || dstLen == 0 {
		return
	}
	out := unsafe.Slice((*byte)(unsafe.Pointer(dst)), dstLen)
	n := copy(out[:len(out)-1], s)
	out[n] = 0
}

func wgFail(errOut *C.char, errLen C.size_t, err error) C.int {
	wgWriteCString(errOut, errLen, err.Error())
	return -1
}

// tailscale_wg_start starts a tunnel from a config JSON (see the top of this
// file) and its loopback SOCKS5 proxy. It writes the proxy's "127.0.0.1:port"
// to addr_out and its password (32 characters, username "tsnet") to
// cred_out, which must hold 33 bytes. Returns a tunnel handle > 0, or -1 with
// a message in err_out.
//
//export tailscale_wg_start
func tailscale_wg_start(configJSON *C.char, addrOut *C.char, addrLen C.size_t, credOut *C.char, errOut *C.char, errLen C.size_t) C.int {
	wgWriteCString(addrOut, addrLen, "")
	wgWriteCString(credOut, 33, "")
	wgWriteCString(errOut, errLen, "")
	if configJSON == nil || addrOut == nil || credOut == nil {
		return wgFail(errOut, errLen, errors.New("tailscale_wg_start: nil argument"))
	}
	t, addr, cred, err := wgStart(C.GoString(configJSON))
	if err != nil {
		return wgFail(errOut, errLen, err)
	}
	if int(addrLen) <= len(addr) {
		t.stop()
		return wgFail(errOut, errLen, fmt.Errorf("tailscale_wg_start: addr_out holds %d bytes, need %d", addrLen, len(addr)+1))
	}
	wgWriteCString(addrOut, addrLen, addr)
	wgWriteCString(credOut, 33, cred)

	wgTunnels.mu.Lock()
	defer wgTunnels.mu.Unlock()
	if wgTunnels.m == nil {
		wgTunnels.m = make(map[C.int]*wgTunnel)
	}
	wgTunnels.next++
	h := wgTunnels.next
	wgTunnels.m[h] = t
	return h
}

// tailscale_wg_dial opens a TCP connection through the tunnel to addr, an
// IP-literal "ip:port" or "[ipv6]:port". The connection is a socketpair end
// written to conn_out, as with tailscale_dial. Returns 0, EBADF for an
// unknown handle, or -1 with a message in err_out.
//
//export tailscale_wg_dial
func tailscale_wg_dial(handle C.int, addr *C.char, connOut *C.int, errOut *C.char, errLen C.size_t) C.int {
	wgWriteCString(errOut, errLen, "")
	wgTunnels.mu.Lock()
	t := wgTunnels.m[handle]
	wgTunnels.mu.Unlock()
	if t == nil {
		return C.EBADF
	}
	if addr == nil || connOut == nil {
		return wgFail(errOut, errLen, errors.New("tailscale_wg_dial: nil argument"))
	}
	c, err := t.dial(context.Background(), C.GoString(addr))
	if err != nil {
		return wgFail(errOut, errLen, err)
	}
	// newConn only reads the server to record it; a tunnel has none.
	if err := newConn(&server{}, c, connOut); err != nil {
		c.Close()
		return wgFail(errOut, errLen, err)
	}
	return 0
}

// tailscale_wg_stop stops a tunnel: its SOCKS5 port closes and its open
// connections end. Returns 0, or EBADF for an unknown handle.
//
//export tailscale_wg_stop
func tailscale_wg_stop(handle C.int) C.int {
	wgTunnels.mu.Lock()
	t := wgTunnels.m[handle]
	delete(wgTunnels.m, handle)
	wgTunnels.mu.Unlock()
	if t == nil {
		return C.EBADF
	}
	t.stop()
	return 0
}

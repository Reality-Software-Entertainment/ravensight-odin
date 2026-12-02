// playtest_socket_windows.odin - the pause hook's connect to the runner on
// 127.0.0.1 (Windows). core:net's connect blocks, but to a loopback port it
// answers at once (accepted or refused); the socket is non-blocking after.

package ravensight

import "core:net"

@(private)
_playtest_connect_start :: proc(port: int) -> (net.TCP_Socket, Playtest_Connect_Status) {
	sock, err := net.dial_tcp_from_endpoint(net.Endpoint{net.IP4_Loopback, port})
	if err != nil {
		return {}, .Failed
	}
	if net.set_blocking(sock, false) != nil {
		net.close(sock)
		return {}, .Failed
	}
	return sock, .Connected
}

@(private)
_playtest_connect_poll :: proc(sock: net.TCP_Socket) -> Playtest_Connect_Status {
	return .Connected
}

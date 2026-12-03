#+build !windows
// playtest_socket_other.odin - the pause hook's non-blocking connect to the
// runner on 127.0.0.1 (POSIX). core:net has no non-blocking connect, so the
// socket is made and connected here and then used through core:net.

package ravensight

import "core:net"
import "core:sys/posix"

@(private)
_playtest_connect_start :: proc(port: int) -> (net.TCP_Socket, Playtest_Connect_Status) {
	fd := posix.socket(.INET, .STREAM, .TCP)
	if fd < 0 {
		return {}, .Failed
	}
	sock := net.TCP_Socket(fd)
	if net.set_blocking(sock, false) != nil {
		posix.close(fd)
		return {}, .Failed
	}
	when ODIN_OS == .Darwin {
		// SO_NOSIGPIPE: no SIGPIPE on a write to a runner that went away.
		one: i32 = 1
		posix.setsockopt(fd, posix.SOL_SOCKET, posix.Sock_Option(0x1022), &one, size_of(one))
	}
	addr: posix.sockaddr_in
	when ODIN_OS == .Darwin || ODIN_OS == .FreeBSD || ODIN_OS == .NetBSD || ODIN_OS == .OpenBSD {
		addr.sin_len = size_of(addr)
	}
	addr.sin_family = .INET
	addr.sin_port = posix.in_port_t(u16(port))
	addr.sin_addr.s_addr = posix.in_addr_t(0x7f000001)
	if posix.connect(fd, (^posix.sockaddr)(&addr), posix.socklen_t(size_of(addr))) == .OK {
		return sock, .Connected
	}
	#partial switch posix.errno() {
	case .EINPROGRESS, .EINTR, .EAGAIN:
		return sock, .Pending
	}
	posix.close(fd)
	return {}, .Failed
}

@(private)
_playtest_connect_poll :: proc(sock: net.TCP_Socket) -> Playtest_Connect_Status {
	fds := [1]posix.pollfd{{fd = posix.FD(sock), events = {.OUT}}}
	ready := posix.poll(&fds[0], 1, 0)
	if ready == 0 {
		return .Pending
	}
	if ready < 0 {
		return .Failed
	}
	err: i32
	length := posix.socklen_t(size_of(err))
	if posix.getsockopt(posix.FD(sock), posix.SOL_SOCKET, .ERROR, &err, &length) != .OK || err != 0 {
		return .Failed
	}
	return .Connected
}

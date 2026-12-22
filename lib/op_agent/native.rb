# frozen_string_literal: true

require "socket"
require "rbconfig"

module OpAgent
  # The parts that differ between CRuby and a binary compiled by Spinel
  # (https://github.com/matz/spinel): the peer's uid, passing a file
  # descriptor over the agent socket, how to start the agent, and the data
  # files next to this one.
  #
  # Spinel has no UNIXSocket#getpeereid, #send_io or #recv_io, so a
  # compiled binary calls the same system calls through a small C
  # adapter. Spinel compiles only the branch that RUBY_ENGINE selects.
  module Native
    if RUBY_ENGINE == "spinel"
      # The C adapter. Each function returns a negated errno on failure.
      module C
        ffi_cflags "-D_GNU_SOURCE"
        ffi_source <<~SRC
          #include <errno.h>
          #include <poll.h>
          #include <string.h>
          #include <sys/socket.h>
          #include <sys/types.h>
          #include <sys/uio.h>

          /* The socket is non-blocking: wait for it as CRuby's send_io and
             recv_io do, rather than fail with EAGAIN. */
          static int op_agent_retry(int sock, short events) {
            if (errno == EINTR) return 1;
            if (errno != EAGAIN && errno != EWOULDBLOCK) return 0;
            struct pollfd pfd = { sock, events, 0 };
            while (poll(&pfd, 1, -1) < 0) {
              if (errno != EINTR) return 0;
            }
            return 1;
          }

          long op_agent_peer_uid(int sock) {
            struct ucred cred;
            socklen_t len = sizeof(cred);
            if (getsockopt(sock, SOL_SOCKET, SO_PEERCRED, &cred, &len) != 0) return -errno;
            return (long)cred.uid;
          }

          /* One data byte carries the descriptor, as in CRuby's send_io. */
          long op_agent_send_fd(int sock, int fd) {
            char byte = 0;
            struct iovec iov = { &byte, 1 };
            char control[CMSG_SPACE(sizeof(int))];
            memset(control, 0, sizeof(control));
            struct msghdr msg = { 0 };
            msg.msg_iov = &iov;
            msg.msg_iovlen = 1;
            msg.msg_control = control;
            msg.msg_controllen = sizeof(control);
            struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
            cmsg->cmsg_level = SOL_SOCKET;
            cmsg->cmsg_type = SCM_RIGHTS;
            cmsg->cmsg_len = CMSG_LEN(sizeof(int));
            memcpy(CMSG_DATA(cmsg), &fd, sizeof(int));
            ssize_t n;
            do { n = sendmsg(sock, &msg, MSG_NOSIGNAL); } while (n < 0 && op_agent_retry(sock, POLLOUT));
            return n < 0 ? -errno : 0;
          }

          long op_agent_recv_fd(int sock) {
            char byte;
            struct iovec iov = { &byte, 1 };
            char control[CMSG_SPACE(sizeof(int))];
            struct msghdr msg = { 0 };
            msg.msg_iov = &iov;
            msg.msg_iovlen = 1;
            msg.msg_control = control;
            msg.msg_controllen = sizeof(control);
            ssize_t n;
            do { n = recvmsg(sock, &msg, MSG_CMSG_CLOEXEC); } while (n < 0 && op_agent_retry(sock, POLLIN));
            if (n < 0) return -errno;
            struct cmsghdr *cmsg = CMSG_FIRSTHDR(&msg);
            if (n == 0 || cmsg == NULL || cmsg->cmsg_level != SOL_SOCKET || cmsg->cmsg_type != SCM_RIGHTS)
              return -EBADMSG;
            int fd;
            memcpy(&fd, CMSG_DATA(cmsg), sizeof(int));
            return fd;
          }
        SRC
        ffi_func :op_agent_peer_uid, [:int], :long
        # These two may wait in poll. Offloaded, they leave the worker to the
        # other threads and do not hold up a collection, as CRuby's send_io
        # and recv_io wait outside the GVL.
        ffi_func :op_agent_send_fd, %i[int int], :long, offload: true
        ffi_func :op_agent_recv_fd, [:int], :long, offload: true
      end

      # The data files, built into the binary: the source tree it was
      # compiled from is not there when it runs. The assembler reads them
      # from this directory, which a macro carries, and ends each with a NUL.
      module Embedded
        # Spinel takes String#+ here but no interpolation.
        ffi_source "#define OP_AGENT_DATA_DIR \"" + __dir__ + "\"\n" + <<~'SRC'
          __asm__(
            ".pushsection .rodata\n"
            "op_agent_auth_error_rules:\n"
            ".incbin \"" OP_AGENT_DATA_DIR "/auth_error_rules.yml\"\n"
            ".byte 0\n"
            "op_agent_completion_bash:\n"
            ".incbin \"" OP_AGENT_DATA_DIR "/completion.bash\"\n"
            ".byte 0\n"
            ".popsection\n"
          );

          /* Hidden, so that the code takes their addresses directly. Through
             the GOT, which arm64 goes by otherwise, a local label turns into
             the start of the section, that is the first file. */
          extern const char op_agent_auth_error_rules[] __attribute__((visibility("hidden")));
          extern const char op_agent_completion_bash[] __attribute__((visibility("hidden")));

          const char *op_agent_embedded_auth_error_rules(void) { return op_agent_auth_error_rules; }
          const char *op_agent_embedded_completion_bash(void) { return op_agent_completion_bash; }
        SRC
        ffi_func :op_agent_embedded_auth_error_rules, [], :str
        ffi_func :op_agent_embedded_completion_bash, [], :str
      end

      # A compiled op and op-agent are installed side by side.
      BIN_DIR = File.dirname(File.realpath("/proc/self/exe"))

      # Spinel turns no signal into an exception in a program that
      # contains a thread, as this one does, so the process ends without
      # running ensure. Raise the exceptions CRuby raises instead. The
      # agent replaces these with its own handlers.
      Signal.trap("INT") { raise Interrupt }
      %w[TERM HUP].each { |signal| Signal.trap(signal) { raise SignalException, signal } }

      def self.peer_uid(socket) = check(C.op_agent_peer_uid(socket.fileno))

      def self.send_io(socket, io)
        check(C.op_agent_send_fd(socket.fileno, io.fileno))
        nil
      end

      def self.recv_io(socket)
        fd = C.op_agent_recv_fd(socket.fileno)
        # CRuby raises SocketError when no descriptor arrives.
        raise SocketError, "file descriptor was not passed" if fd == -Errno::EBADMSG::Errno

        IO.for_fd(check(fd), "w")
      end

      def self.agent_command = [File.join(BIN_DIR, "op-agent")]

      # Runs a command line program. A SignalException that ends it ends
      # the process by the signal itself, as in CRuby, rather than with
      # the message and the exit status 1 that Spinel would give it.
      def self.main
        yield
      rescue SignalException => e
        raise if e.is_a?(Interrupt)

        [$stdout, $stderr].each do |io|
          io.flush
        rescue IOError, SystemCallError
          nil # a reader that has gone must not keep the signal from ending the process
        end
        Signal.trap(e.signo, "DEFAULT")
        Process.kill(e.signo, Process.pid)
        raise
      end

      def self.check(result)
        raise SystemCallError.new(nil, -result) if result.negative?

        result
      end

      def self.auth_error_rules = Embedded.op_agent_embedded_auth_error_rules
      def self.completion_template = Embedded.op_agent_embedded_completion_bash
    else
      BIN_DIR = File.expand_path("../../bin", __dir__)

      def self.peer_uid(socket) = socket.getpeereid.first
      def self.send_io(socket, io) = socket.send_io(io)
      def self.recv_io(socket) = socket.recv_io
      def self.agent_command = [RbConfig.ruby, File.join(BIN_DIR, "op-agent")]
      def self.main = yield
      # UTF-8 whatever the locale, as the agent may run without one.
      def self.auth_error_rules = read_data("auth_error_rules.yml")
      def self.completion_template = read_data("completion.bash")
      def self.read_data(name) = File.read(File.join(__dir__, name), mode: "r:bom|utf-8")
    end

    # The wrapper itself, which the official CLI's path must not resolve to.
    def self.wrapper_paths = [File.join(BIN_DIR, "op")]
  end
end

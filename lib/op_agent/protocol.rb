# frozen_string_literal: true

require "json"

module OpAgent
  # Length-prefixed JSON frames exchanged over the Unix domain socket.
  #
  # Each frame is a 4-byte big-endian payload length followed by a UTF-8
  # JSON object. Byte strings travel as Base64 in fields ending in _b64.
  #
  # Reads and writes bypass Ruby's IO buffering (sysread / syswrite) so
  # that a file descriptor passed with UNIXSocket#send_io right after a
  # frame is never consumed by a buffered read.
  module Protocol
    VERSION = 1
    HEADER_SIZE = 4
    ID_PATTERN = /\A[A-Za-z0-9-]{1,64}\z/

    REQUEST_TYPES = %w[execute resolve check_account status unlock lock stop auth_result].freeze
    RESPONSE_TYPES = %w[result resolved status_result ok error auth_required].freeze
    TYPES = (REQUEST_TYPES + RESPONSE_TYPES).freeze

    module_function

    def write(io, message, max_size:, timeout:)
      payload = JSON.generate(message.merge("version" => VERSION))
      raise ProtocolError, "frame of #{payload.bytesize} bytes exceeds the limit" if payload.bytesize > max_size

      write_all(io, [payload.bytesize].pack("N") + payload.b, deadline(timeout))
    end

    # Returns the decoded message, or nil if the peer closed the
    # connection cleanly before sending a new frame.
    def read(io, max_size:, timeout:)
      limit = deadline(timeout)
      header = read_exact(io, HEADER_SIZE, limit, eof_ok: true)
      return nil if header.nil?

      size = header.unpack1("N")
      raise ProtocolError, "empty frame" if size.zero?
      raise ProtocolError, "frame of #{size} bytes exceeds the limit" if size > max_size

      payload = read_exact(io, size, limit, eof_ok: false)
      validate!(parse(payload))
    end

    def encode_bytes(bytes)
      [bytes.b].pack("m0")
    end

    def decode_bytes(value)
      raise ProtocolError, "expected a Base64 string" unless value.is_a?(String)

      value.unpack1("m0")
    rescue ArgumentError
      raise ProtocolError, "invalid Base64"
    end

    def validate!(message)
      raise ProtocolError, "frame is not a JSON object" unless message.is_a?(Hash)
      raise ProtocolError, "unsupported protocol version" unless message["version"] == VERSION
      raise ProtocolError, "unknown message type" unless TYPES.include?(message["type"])
      raise ProtocolError, "invalid request id" unless message["id"].is_a?(String) && message["id"].match?(ID_PATTERN)

      message
    end

    def parse(payload)
      JSON.parse(payload.force_encoding(Encoding::UTF_8))
    rescue JSON::ParserError, EncodingError
      raise ProtocolError, "malformed JSON frame"
    end

    def deadline(timeout)
      Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    end

    def remaining(limit)
      left = limit - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise ProtocolError, "timed out waiting for the peer" if left <= 0

      left
    end

    def read_exact(io, size, limit, eof_ok:)
      buffer = +"".b
      while buffer.bytesize < size
        IO.select([io], nil, nil, remaining(limit)) or raise ProtocolError, "timed out waiting for the peer"
        begin
          buffer << io.sysread(size - buffer.bytesize)
        rescue EOFError
          return nil if eof_ok && buffer.empty?

          raise ProtocolError, "connection closed in the middle of a frame"
        rescue Errno::ECONNRESET
          raise ProtocolError, "connection reset by peer"
        end
      end
      buffer
    end

    def write_all(io, data, limit)
      until data.empty?
        IO.select(nil, [io], nil, remaining(limit)) or raise ProtocolError, "timed out writing to the peer"
        begin
          written = io.syswrite(data)
        rescue Errno::EPIPE, Errno::ECONNRESET
          raise ProtocolError, "connection closed by peer"
        end
        data = data.byteslice(written..)
      end
    end
  end
end

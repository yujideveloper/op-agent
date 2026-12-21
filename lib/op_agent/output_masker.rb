# frozen_string_literal: true

module OpAgent
  # Replaces secret values in a stream of output, as the official `op run`
  # does unless --no-masking is given.
  #
  # Output passes through as it arrives. Only a tail that could be the
  # start of a secret is held back until the next chunk shows whether it
  # is one, so a secret split across reads is still replaced.
  class OutputMasker
    PLACEHOLDER = "<concealed by 1Password>".b.freeze

    def initialize(secrets)
      @secrets = secrets.map(&:b).reject(&:empty?).uniq.sort_by { |s| -s.bytesize }
      @pattern = Regexp.union(@secrets) unless @secrets.empty?
      @pending = +"".b
    end

    # Returns the part of +data+ (with what was held back) that is safe to
    # write now.
    def feed(data)
      return data.b if @pattern.nil?

      @pending << data.b
      output = +"".b
      position = 0
      while (match = @pattern.match(@pending, position))
        break if longer_secret_may_follow?(match.begin(0))

        output << @pending.byteslice(position, match.begin(0) - position) << PLACEHOLDER
        position = match.end(0)
      end
      hold = hold_start(position, match&.begin(0))
      output << @pending.byteslice(position, hold - position)
      @pending = @pending.byteslice(hold..)
      output
    end

    # Returns what is still held back, masked, once the stream has ended.
    def finish
      rest = @pattern ? @pending.gsub(@pattern, PLACEHOLDER) : @pending
      @pending = +"".b
      rest
    end

    private

    # Whether the bytes from +start+ are the beginning of a secret longer
    # than what has arrived, so the match there cannot be decided yet.
    def longer_secret_may_follow?(start)
      tail = @pending.byteslice(start..)
      @secrets.any? { |s| s.bytesize > tail.bytesize && s.start_with?(tail) }
    end

    # Where the held-back tail starts: at an undecided match, or at the
    # longest suffix after +position+ that begins some secret.
    def hold_start(position, undecided)
      return undecided if undecided

      longest = [@secrets.first.bytesize - 1, @pending.bytesize - position].min
      longest.downto(1) do |length|
        start = @pending.bytesize - length
        tail = @pending.byteslice(start..)
        return start if @secrets.any? { |s| s.start_with?(tail) }
      end
      @pending.bytesize
    end
  end
end

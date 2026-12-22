# frozen_string_literal: true

RSpec.describe OpAgent::Commands::Run do
  describe "without masking" do
    let(:pipes) { { stdout: IO.pipe, stderr: IO.pipe } }
    let(:readers) { pipes.transform_values(&:first) }
    let(:writers) { pipes.transform_values { |(_, writer)| writer.tap { |io| io.sync = false } } }
    let(:calls) { [] }

    # Records the command and what its output's readers had received by
    # then, in place of replacing the process.
    let(:exec) do
      lambda do |_environment, (command, _), *|
        received = readers.transform_values { |io| io.closed? ? nil : io.read_nonblock(100, exception: false) }
        calls << [command, received]
      end
    end

    before { writers.each { |name, io| io.write("buffered #{name}") } }

    after do
      pipes.each_value do |ios|
        ios.each do |io|
          io.close
        rescue SystemCallError
          nil # a writer whose reader has gone cannot write out its buffer
        end
      end
    end

    def run_command
      described_class.new(client: nil, output: nil, env: {}, exec: exec, **writers)
                     .call(["--no-masking", "--", "true"])
    end

    it "writes out what stdout and stderr still buffer before exec" do
      run_command

      expect(calls).to eq([["true", { stdout: "buffered stdout", stderr: "buffered stderr" }]])
    end

    it "starts the command when the reader of its output has gone" do
      readers.each_value(&:close)

      run_command

      expect(calls).to eq([["true", { stdout: nil, stderr: nil }]])
    end
  end
end

# frozen_string_literal: true

RSpec.describe OpAgent::OutputMasker do
  let(:placeholder) { "<concealed by 1Password>" }

  def run(masker, *chunks)
    chunks.map { |chunk| masker.feed(chunk) } + [masker.finish]
  end

  it "replaces every occurrence, including one split across chunks" do
    masker = described_class.new(["s3cret value"])
    out = run(masker, "a s3cret value b s3c", "ret val", "ue c")
    expect(out.join).to eq("a #{placeholder} b #{placeholder} c")
  end

  it "holds back only what could start a secret" do
    masker = described_class.new(["s3cret"])
    expect(masker.feed("progress 10%\r")).to eq("progress 10%\r")
    expect(masker.feed("done s3")).to eq("done ")
    expect(masker.feed("x")).to eq("s3x")
  end

  it "prefers the longer of two secrets that start alike" do
    masker = described_class.new(%w[abc abcdef])
    out = run(masker, "1 abcd", "ef 2 abc 3")
    expect(out.join).to eq("1 #{placeholder} 2 #{placeholder} 3")
    expect(out.first).to eq("1 ")
  end

  it "masks what is held back when the stream ends" do
    masker = described_class.new(%w[abc abcdef])
    expect(run(masker, "x abcd").join).to eq("x #{placeholder}d")
  end

  it "passes bytes through untouched when there is nothing to mask" do
    masker = described_class.new(["", ""])
    expect(run(masker, "\xff\x00 raw".b).join).to eq("\xff\x00 raw".b)
  end
end

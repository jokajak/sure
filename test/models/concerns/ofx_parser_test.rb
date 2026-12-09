require "minitest/autorun"
require_relative "../../../app/models/concerns/ofx_parser"

class OfxParserTest < Minitest::Test
  FIXTURES = File.expand_path("../../fixtures/files/imports", __dir__)

  def test_legacy_ofx_with_unclosed_tags_and_xml_qfx
    bank = parse(File.binread(File.join(FIXTURES, "bank.ofx")))
    card = parse(File.binread(File.join(FIXTURES, "card.qfx")))

    assert_equal "Depository", bank.fetch("kind")
    assert_equal "CreditCard", card.fetch("kind")
    assert_equal [ "-5.25", "-5.25" ], bank.fetch("transactions").map { |row| row.fetch("amount") }
    assert_equal 2, bank.fetch("transactions").map { |row| row.fetch("external_id") }.uniq.size
    assert_equal "Coffee & Tea", bank.fetch("transactions").first.fetch("name")
    assert_equal "10.5", card.fetch("transactions").first.fetch("amount")
  end

  def test_identical_duplicate_and_conflicting_fitids
    file = File.binread(File.join(FIXTURES, "bank.ofx")).sub("synthetic-2", "synthetic-1")
    assert_equal 1, parse(file).fetch("transactions").size

    error = assert_raises(OfxParser::Error) { parse(file.sub("-5.25", "-1.25")) }
    assert_equal "conflicting_id", error.message
  end

  def test_normalized_sgml_reads_without_its_header
    xml = OfxParser.normalize(File.binread(File.join(FIXTURES, "bank.ofx")))

    assert_match(/\A<OFX>/, xml)
    assert_equal Encoding::UTF_8, xml.encoding
    assert_equal parse(File.binread(File.join(FIXTURES, "bank.ofx"))), OfxParser.read(xml, max_rows: 10)
  end

  def test_rejects_doctype
    error = assert_raises(OfxParser::Error) { parse("<!DOCTYPE OFX><OFX/>") }
    assert_equal "invalid_file", error.message
  end

  def test_rejects_oversized_transaction_lists
    error = assert_raises(OfxParser::Error) do
      OfxParser.parse(File.binread(File.join(FIXTURES, "bank.ofx")), max_rows: 1)
    end
    assert_equal "too_many_rows", error.message
  end

  private
    def parse(file)
      OfxParser.parse(file, max_rows: 10)
    end
end

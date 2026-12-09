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

  def test_comma_decimals_latin1_charsets_and_unknown_empty_tags
    statement = ->(header, amount, extra = "") do
      "OFXHEADER:100\r\nDATA:OFXSGML\r\n#{header}\r\n\r\n<OFX>\r\n<BANKMSGSRSV1><STMTTRNRS><STMTRS><CURDEF>BRL\r\n" \
        "<BANKACCTFROM><BANKID>1<ACCTID>123\r\n</BANKACCTFROM><BANKTRANLIST>\r\n" \
        "<STMTTRN>\r\n<TRNTYPE>DEBIT\r\n<DTPOSTED>20261101120000[-3:BRT]\r\n<TRNAMT>#{amount}\r\n<FITID>A1\r\n#{extra}" \
        "<MEMO>Padaria S\xE3o Jo\xE3o\r\n</STMTTRN>\r\n</BANKTRANLIST></STMTRS></STMTTRNRS></BANKMSGSRSV1></OFX>".b
    end

    [ "CHARSET:1252", "CHARSET:ISO-8859-1", "CHARSET:8859-1", "CHARSET:NONE" ].each do |header|
      row = parse(statement.(header, "-12,50", "<SIC>\r\n")).fetch("transactions").first
      assert_equal "-12.5", row.fetch("amount"), header
      assert_equal "Padaria S\u00E3o Jo\u00E3o", row.fetch("notes"), header
    end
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

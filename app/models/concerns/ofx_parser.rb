require "bigdecimal"
require "date"
require "digest"
require "json"
require "nokogiri"
require "set"

# Reads one posted bank or credit-card statement. QFX uses the same OFX
# transaction aggregates; Quicken's extra sign-on fields are not needed here.
module OfxParser
  class Error < StandardError; end

  SGML_SCALARS = %w[ACCTID ACCTTYPE BANKID BRANCHID CHECKNUM CODE CORRECTACTION CORRECTFITID CURDEF DTASOF DTEND DTPOSTED DTSTART DTUSER FID FITID INTU.BID LANGUAGE MEMO NAME ORG REFNUM SEVERITY TRNAMT TRNTYPE TRNUID].freeze

  BANK_ACCOUNT_TYPES = %w[CHECKING SAVINGS MONEYMRKT CD CREDITLINE].freeze

  module_function

  def parse(bytes, max_rows:)
    read(normalize(bytes), max_rows: max_rows)
  end

  # Decodes an upload and converts OFX 1.x SGML to UTF-8 XML for parsing.
  def normalize(bytes)
    text = utf8(bytes)
    raise Error, :invalid_file if text.match?(/<!DOCTYPE|<!ENTITY/i)
    return text unless text.match?(/\A\s*OFXHEADER\s*:/i)

    root_at = text.index(/<OFX\s*>/i)
    raise Error, :invalid_file unless root_at

    sgml_to_xml(text[root_at..])
  rescue EncodingError
    raise Error, :invalid_file
  end

  def read(xml, max_rows:)
    raise Error, :invalid_file if xml.match?(/<!DOCTYPE|<!ENTITY/i)

    document = Nokogiri::XML(xml, nil, "UTF-8") { |config| config.strict.nonet }
    raise Error, :invalid_file unless document.root&.name == "OFX"

    banks = document.xpath("/OFX/BANKMSGSRSV1/STMTTRNRS/STMTRS")
    cards = document.xpath("/OFX/CREDITCARDMSGSRSV1/CCSTMTTRNRS/CCSTMTRS")
    raise Error, :single_statement unless banks.size + cards.size == 1
    raise Error, :single_statement if document.at_xpath("/OFX/INVSTMTMSGSRSV1")

    kind = cards.empty? ? "Depository" : "CreditCard"
    statement = banks.first || cards.first
    source = statement.at_xpath(kind == "CreditCard" ? "./CCACCTFROM" : "./BANKACCTFROM")
    # Keep the statement kind used by existing FITID hashes separate from the
    # account type advertised by the bank.
    bank_type = value(source, "ACCTTYPE").upcase
    account_type = if kind == "CreditCard"
      "credit_card"
    elsif BANK_ACCOUNT_TYPES.include?(bank_type)
      bank_type.downcase
    end
    account_id = value(source, "ACCTID")
    currency = value(statement, "CURDEF").upcase
    raise Error, :invalid_file if account_id.empty? || !currency.match?(/\A[A-Z]{3}\z/)

    records = statement.xpath("./BANKTRANLIST/STMTTRN")
    raise Error, :empty if records.empty?
    raise Error, :too_many_rows if records.size > max_rows

    seen = {}
    transactions = records.map do |record|
      fitid = value(record, "FITID")
      raise Error, :missing_id if fitid.empty? || record.xpath("./FITID").size != 1
      raise Error, :correction if record.at_xpath("./CORRECTFITID") || record.at_xpath("./CORRECTACTION")

      date = value(record, "DTPOSTED")[/\A\d{8}/]
      raise Error, :invalid_transaction unless date

      raw_amount = value(record, "TRNAMT")
      # Some banks, notably Brazilian ones, use a comma as the decimal mark.
      raw_amount = raw_amount.tr(",", ".") if raw_amount.match?(/\A[+-]?\d{1,15},\d{1,4}\z/)
      raise Error, :invalid_transaction unless raw_amount.match?(/\A[+-]?(?:\d{1,15}(?:\.\d{0,4})?|\.\d{1,4})\z/)

      # The destination account scopes the entry index. The source account ID
      # scopes the bank's FITID, which banks only keep unique per account.
      external_id = Digest::SHA256.hexdigest(JSON.generate([ kind, account_id, fitid ]))
      row = {
        "external_id" => external_id,
        "date" => Date.strptime(date, "%Y%m%d").iso8601,
        "amount" => BigDecimal(raw_amount).to_s("F"),
        "name" => value(record, "NAME"),
        "notes" => value(record, "MEMO")
      }
      if seen.key?(external_id)
        raise Error, :conflicting_id unless seen[external_id] == row
        next
      end
      seen[external_id] = row
      row
    end.compact

    { "kind" => kind, "account_type" => account_type, "currency" => currency, "transactions" => transactions }.compact
  rescue Nokogiri::XML::SyntaxError, EncodingError
    raise Error, :invalid_file
  rescue Date::Error, ArgumentError
    raise Error, :invalid_transaction
  end

  def value(node, name)
    node&.at_xpath("./#{name}")&.text.to_s.strip
  end

  def utf8(bytes)
    bytes = bytes.b
    if bytes.start_with?("\xFF\xFE".b, "\xFE\xFF".b)
      return bytes.force_encoding("UTF-16").encode("UTF-8")
    end

    header = bytes.byteslice(0, 4096).split("<OFX".b, 2).first.to_s
    encoding = if header.match?(/^CHARSET\s*:\s*1252\s*$/i)
      "Windows-1252"
    elsif header.match?(/^CHARSET\s*:\s*(?:ISO-)?8859-1\s*$/i)
      "ISO-8859-1"
    end

    # Files without a usable CHARSET are UTF-8 when their bytes are valid
    # UTF-8; otherwise they are almost always Windows-1252.
    unless encoding
      encoding = bytes.dup.force_encoding("UTF-8").valid_encoding? ? "UTF-8" : "Windows-1252"
    end
    bytes.force_encoding(encoding).encode("UTF-8").delete_prefix("\uFEFF")
  end

  def sgml_to_xml(text)
    # OFX 1.x omits closing tags for scalar values, not aggregates. Convert
    # each scalar before using the same strict XML reader as OFX 2.x. An
    # empty tag is an aggregate only if the file closes that tag somewhere,
    # so unknown empty scalars are closed too.
    closed = text.scan(%r{</([A-Za-z][A-Za-z0-9.]*)\s*>}).flatten.to_set
    text.gsub(%r{<([A-Za-z][A-Za-z0-9.]*)>([^<]*)(</\1>)?}) do |match|
      tag = Regexp.last_match(1)
      value = Regexp.last_match(2)
      terminated = Regexp.last_match(3)
      next match if value.strip.empty? && closed.include?(tag) && !SGML_SCALARS.include?(tag)

      escaped = value.gsub(/&(?!amp;|lt;|gt;|quot;|apos;|#\d+;|#x[0-9a-fA-F]+;)/, "&amp;")
      "<#{tag}>#{escaped}#{terminated || "</#{tag}>"}"
    end
  end
end

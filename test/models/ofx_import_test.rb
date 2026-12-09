require "test_helper"

class OfxImportTest < ActiveSupport::TestCase
  setup do
    @account = accounts(:depository)
    @family = @account.family
  end

  test "stages the statement as editable rows with the bank's sign" do
    import = stage(file_fixture("imports/bank.ofx").read)

    assert_equal 2, import.rows_count
    assert import.cleaned?
    assert import.publishable?
    assert_equal [ "-5.25", "-5.25" ], import.rows.ordered.pluck(:amount)
    assert_equal BigDecimal("5.25"), import.rows.ordered.first.signed_amount
    assert_equal "Coffee & Tea", import.rows.ordered.first.name
    assert_equal({ transactions: 2 }, import.dry_run)
  end

  test "persists only hashed source IDs through staging and publishing for OFX and QFX" do
    [ [ "bank.ofx", @account, "test-account-001" ],
      [ "card.qfx", accounts(:credit_card), "test-card-001" ] ].each do |fixture, destination, source_account_id|
      import = stage(file_fixture("imports/#{fixture}").read, destination).reload

      assert_nil import.raw_file_str
      assert_equal %w[currency external_ids kind], import.extracted_data.keys.sort
      ids = import.extracted_data.fetch("external_ids")
      assert_equal import.rows_count, ids.size
      ids.each { |id| assert_match(/\A[0-9a-f]{64}\z/, id) }
      refute_includes import.attributes.to_json, source_account_id
      refute_includes import.rows.map(&:attributes).to_json, source_account_id

      import.import!

      assert_equal ids.sort, import.entries.pluck(:external_id).sort
      refute_includes import.entries.map(&:attributes).to_json, source_account_id
    end
  end

  test "imports edited rows and keeps the hashed transaction id" do
    import = stage(file_fixture("imports/bank.ofx").read)
    import.rows.ordered.first.update!(name: "Corner cafe", amount: "-6.00")

    import.import!

    entry = import.entries.find_by!(name: "Corner cafe")
    assert_equal BigDecimal("6.00"), entry.amount
    assert_equal OfxImport::SOURCE, entry.source
    assert entry.external_id.present?
  end

  test "skips transactions already imported by FITID but preserves identical purchases with distinct IDs" do
    source = file_fixture("imports/bank.ofx").read
    original = stage(source.sub(%r{<STMTTRN>.*?</STMTTRN>}m, ""))
    overlap = stage(source)
    assert_equal 0, overlap.already_imported_count

    assert_difference "@account.entries.count", 2 do
      original.import!
      assert_equal 1, overlap.already_imported_count
      assert_equal({ transactions: 1 }, overlap.dry_run)
      overlap.import!
    end

    original.revert
    assert_equal 1, @account.entries.where(source: OfxImport::SOURCE).count
    assert_equal BigDecimal("5.25"), overlap.entries.sole.amount
  end

  test "an edited existing entry does not block an overlapping import" do
    source = file_fixture("imports/bank.ofx").read
    first = stage(source)
    first.import!
    first.entries.first.update!(amount: 99)

    overlap = stage(source)
    assert overlap.publishable?
    assert_no_difference "@account.entries.count" do
      overlap.import!
    end
  end

  test "rejects a file with a missing transaction id" do
    error = assert_raises(OfxParser::Error) do
      stage(file_fixture("imports/bank.ofx").read.sub("<FITID>synthetic-1", ""))
    end
    assert_equal "missing_id", error.message
  end

  test "imports a QFX credit without requiring a bank id" do
    card = accounts(:credit_card)
    import = stage(file_fixture("imports/card.qfx").read, card)
    import.import!
    assert_equal BigDecimal("-10.50"), import.entries.sole.amount
    assert_equal "Store & Company", import.entries.sole.name
  end

  private
    def stage(content, account = @account)
      OfxImport.create!(family: @family).tap do |import|
        import.stage!(file: StringIO.new(content), destination: account)
      end
    end
end

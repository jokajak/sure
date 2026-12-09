require "test_helper"

class OfxImportTest < ActiveSupport::TestCase
  setup do
    @account = accounts(:depository)
    @family = @account.family
  end

  test "deduplicates overlap by FITID but preserves identical purchases with distinct IDs" do
    source = file_fixture("imports/bank.ofx").read
    original = stage(source.sub(%r{<STMTTRN>.*?</STMTTRN>}m, ""))
    overlap = stage(source)
    assert_equal({ new: 2, existing: 0, conflicts: 0 }, overlap.review)

    assert_difference "@account.entries.count", 2 do
      original.import!
      assert_equal({ new: 1, existing: 1, conflicts: 0 }, overlap.review)
      overlap.import!
    end

    original.revert
    assert_equal 1, @account.entries.where(source: OfxImport::SOURCE).count
    assert_equal BigDecimal("5.25"), overlap.entries.sole.amount
  end

  test "reports changed or missing transaction ids without silent writes" do
    source = file_fixture("imports/bank.ofx").read
    stage(source).import!
    changed = stage(source.sub("-5.25", "-7.25"))
    assert_equal({ new: 0, existing: 1, conflicts: 1 }, changed.review)
    assert_not changed.publishable?
    assert_no_difference "@account.entries.count" do
      assert_raises(Import::InvalidRowDataError) { changed.import! }
    end
    error = assert_raises(OfxParser::Error) do
      stage(source.sub("<FITID>synthetic-1", ""))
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

class OfxImport < Import
  SOURCE = "ofx_file"
  ACCOUNT_TYPES = %w[Depository CreditCard].freeze

  def self.destination_accounts(user)
    user.family.accounts.writable_by(user).visible.where(accountable_type: ACCOUNT_TYPES)
  end

  def stage!(file:, destination:)
    raise OfxParser::Error, :missing_file unless file.respond_to?(:read) && file.respond_to?(:size)
    raise OfxParser::Error, :too_large if file.size > MAX_CSV_SIZE

    payload = OfxParser.parse(file.read, max_rows: max_row_count)
    unless compatible?(destination, payload)
      raise OfxParser::Error, :wrong_account
    end

    with_lock do
      if configuration_locked?
        raise OfxParser::Error, :locked
      end

      # Keep normalized transactions, not the uploaded statement or its raw
      # account identifiers, in the existing import draft.
      update!(account: destination, raw_file_str: JSON.generate(payload),
        rows_count: payload.fetch("transactions").size, status: :pending, error: nil)
    end
  end

  def requires_csv_workflow?
    false
  end

  def configured?
    uploaded? && account.present?
  end

  alias_method :cleaned?, :configured?

  def configuration_locked?
    (!pending? && !failed?) || data_committed?
  end

  def publishable?
    configured? && compatible?(account, payload) && review[:conflicts].zero?
  end

  def dry_run
    return {} unless configured?

    { transactions: review[:new] }
  end

  def review
    new_rows, existing, conflicts = partition_rows
    { new: new_rows.size, existing: existing, conflicts: conflicts }
  end

  def import!
    # Re-check after getting the account lock: two previews can be staged
    # before either confirms. The entry index also enforces uniqueness.
    account.with_lock do
      new_rows, _, conflicts = partition_rows
      unless compatible?(account, payload) && conflicts.zero?
        raise Import::InvalidRowDataError, I18n.t("imports.ofx.errors.conflicting_import")
      end

      transactions = new_rows.map do |row|
        Transaction.new(entry: Entry.new(
          account: account,
          import: self,
          import_locked: true,
          source: SOURCE,
          external_id: row.fetch("external_id"),
          date: row.fetch("date"),
          currency: payload.fetch("currency"),
          amount: row.fetch("amount"),
          name: row.fetch("name").presence || I18n.t("imports.ofx.transaction"),
          notes: row.fetch("notes").presence
        ))
      end
      Transaction.import!(transactions, recursive: true) if transactions.any?
    end
  end

  private
    def payload
      @payload = nil if @payload_raw != raw_file_str
      @payload_raw = raw_file_str
      @payload ||= JSON.parse(raw_file_str)
    end

    def compatible?(destination, parsed)
      destination && destination.family_id == family_id &&
        destination.accountable_type == parsed.fetch("kind") && destination.currency == parsed.fetch("currency")
    end

    def partition_rows
      rows = payload.fetch("transactions")
      currency = payload.fetch("currency")
      entries = account.entries.where(source: SOURCE, external_id: rows.pluck("external_id")).index_by(&:external_id)

      new_rows = []
      existing = conflicts = 0
      rows.each do |row|
        entry = entries[row.fetch("external_id")]
        if entry.nil?
          new_rows << row
        elsif entry.transaction? && entry.date.iso8601 == row.fetch("date") &&
            entry.amount == BigDecimal(row.fetch("amount")) && entry.currency == currency
          existing += 1
        else
          conflicts += 1
        end
      end
      [ new_rows, existing, conflicts ]
    end
end

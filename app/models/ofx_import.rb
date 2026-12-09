class OfxImport < Import
  SOURCE = "ofx_file"
  ACCOUNT_TYPES = %w[Depository CreditCard].freeze

  def self.destination_accounts(user)
    user.family.accounts.writable_by(user).visible.where(accountable_type: ACCOUNT_TYPES)
  end

  # Validates the statement against the destination, keeps the normalized file
  # and turns its transactions into rows for the clean step.
  def stage!(file:, destination:)
    raise OfxParser::Error, :missing_file unless file.respond_to?(:read) && file.respond_to?(:size)
    raise OfxParser::Error, :too_large if file.size > MAX_CSV_SIZE

    xml = OfxParser.normalize(file.read)
    payload = OfxParser.read(xml, max_rows: max_row_count)
    raise OfxParser::Error, :wrong_account unless compatible?(destination, payload)

    with_lock do
      raise OfxParser::Error, :locked if configuration_locked?

      # Rows hold dates in ISO 8601 and amounts with the bank's sign
      # (inflows positive), so the base row helpers convert them.
      update!(account: destination, raw_file_str: xml, status: :pending, error: nil,
        date_format: "%Y-%m-%d", amount_type_strategy: "signed_amount",
        signage_convention: "inflows_positive", number_format: "1,234.56")
      generate_rows_from_csv
      sync_mappings
    end
  end

  def generate_rows_from_csv
    rows.destroy_all
    reset_payload

    mapped_rows = payload.fetch("transactions").map.with_index(1) do |transaction, index|
      {
        source_row_number: index,
        date: transaction.fetch("date"),
        amount: transaction.fetch("amount"),
        currency: payload.fetch("currency"),
        name: transaction.fetch("name").presence || I18n.t("imports.ofx.transaction"),
        notes: transaction.fetch("notes")
      }
    end

    rows.insert_all!(mapped_rows) if mapped_rows.any?
    rows.reset
    update_column(:rows_count, rows.count)
  end

  def requires_csv_workflow?
    false
  end

  def column_keys
    %i[date amount name notes]
  end

  def required_column_keys
    %i[date amount]
  end

  def configured?
    account.present? && super
  end

  def configuration_locked?
    (!pending? && !failed?) || data_committed?
  end

  def publishable?
    super && compatible?(account, payload)
  end

  def publishable_from_validation_stats?(invalid_rows_count:)
    super && compatible?(account, payload)
  end

  def dry_run
    return {} unless configured?

    { transactions: new_rows.size }
  end

  # Rows whose bank transaction ID is already in the account are skipped on
  # publish, whatever the existing entry now says.
  def already_imported_count
    configured? ? rows_count - new_rows.size : 0
  end

  def import!
    transaction do
      # Two imports of overlapping files can be confirmed together; the lock
      # makes the second one see the first one's entries and skip them.
      account.with_lock do
        currency = payload.fetch("currency")
        transactions = new_rows.map do |row|
          Transaction.new(entry: Entry.new(
            account: account,
            import: self,
            import_locked: true,
            source: SOURCE,
            external_id: external_id_for(row),
            date: row.date_iso,
            currency: currency,
            amount: row.signed_amount,
            name: row.name.presence || I18n.t("imports.ofx.transaction"),
            notes: row.notes.presence
          ))
        end
        Transaction.import!(transactions, recursive: true) if transactions.any?
      end
    end
  end

  private
    def payload
      @payload ||= OfxParser.read(raw_file_str, max_rows: max_row_count)
    end

    def reset_payload
      @payload = nil
    end

    # The bank's transaction ID stays with the parsed file; rows only carry
    # the editable fields, matched back by position.
    def external_id_for(row)
      payload.fetch("transactions").fetch(row.source_row_number - 1).fetch("external_id")
    end

    def new_rows
      ordered = rows.ordered.to_a
      ids = ordered.map { |row| external_id_for(row) }
      existing = account.entries.where(source: SOURCE, external_id: ids).pluck(:external_id).to_set
      ordered.reject { |row| existing.include?(external_id_for(row)) }
    end

    def compatible?(destination, parsed)
      destination.present? && destination.family_id == family_id &&
        destination.accountable_type == parsed.fetch("kind") && destination.currency == parsed.fetch("currency")
    end
end

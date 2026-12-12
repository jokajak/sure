class OfxImport < Import
  SOURCE = "ofx_file"
  ACCOUNT_TYPES = %w[Depository CreditCard Loan OtherLiability].freeze
  BANK_SUBTYPES = { "checking" => "checking", "savings" => "savings", "moneymrkt" => "money_market", "cd" => "cd" }.freeze

  def self.destination_accounts(user)
    user.family.accounts.writable_by(user).visible.where(accountable_type: ACCOUNT_TYPES)
  end

  # Parse once without retaining the statement or its source account ID.
  # Only editable rows and the metadata needed to confirm them are persisted.
  def stage!(file:, destination:)
    raise OfxParser::Error, :missing_file unless file.respond_to?(:read) && file.respond_to?(:size)
    raise OfxParser::Error, :too_large if file.size > MAX_CSV_SIZE

    raise OfxParser::Error, :unavailable_account unless eligible_destination?(destination)
    payload = OfxParser.parse(file.read, max_rows: max_row_count)
    unless destination.currency == payload.fetch("currency")
      raise OfxParser::Error, :currency_mismatch
    end

    with_lock do
      raise OfxParser::Error, :locked if configuration_locked?

      # Rows hold dates in ISO 8601 and amounts with the bank's sign
      # (inflows positive), so the base row helpers convert them.
      metadata = payload.slice("kind", "account_type", "currency").merge(
        "external_ids" => payload.fetch("transactions").pluck("external_id")
      )
      update!(account: destination, raw_file_str: nil, extracted_data: metadata, status: :pending, error: nil,
        date_format: "%Y-%m-%d", amount_type_strategy: "signed_amount",
        signage_convention: "inflows_positive", number_format: "1,234.56")
      stage_rows!(payload)
      sync_mappings
    end
  end

  def uploaded?
    extracted_data.present?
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
    super && compatible?(account, extracted_data)
  end

  def publishable_from_validation_stats?(invalid_rows_count:)
    super && compatible?(account, extracted_data)
  end

  def account_type_warning
    return unless account && uploaded?

    type = extracted_data["account_type"] || (extracted_data["kind"] == "CreditCard" ? "credit_card" : "bank")
    matches = case type
    when "credit_card"
      account.accountable_type == "CreditCard"
    when "creditline"
      account.accountable_type.in?(%w[CreditCard OtherLiability]) ||
        (account.accountable_type == "Loan" && account.subtype.in?(%w[line_of_credit home_equity]))
    else
      expected_subtype = BANK_SUBTYPES[type]
      account.accountable_type == "Depository" &&
        (expected_subtype.nil? || account.subtype.blank? || account.subtype == expected_subtype)
    end
    return if matches

    destination_type = Accountable.from_type(account.accountable_type)
    I18n.t("imports.ofx.type_warning.message",
      file_type: I18n.t("imports.ofx.account_types.#{type}"),
      account: account.name,
      destination_type: destination_type.long_subtype_label_for(account.subtype).presence || destination_type.singular_display_name)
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
        currency = extracted_data.fetch("currency")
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
    def stage_rows!(payload)
      rows.destroy_all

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

      rows.insert_all!(mapped_rows)
      rows.reset
      update_column(:rows_count, rows.count)
    end

    # Editable row fields never affect identity. Match the stored hashes by
    # their original position without keeping the bank's account ID or FITID.
    def external_id_for(row)
      extracted_data.fetch("external_ids").fetch(row.source_row_number - 1)
    end

    def new_rows
      ordered = rows.ordered.to_a
      ids = ordered.map { |row| external_id_for(row) }
      existing = account.entries.where(source: SOURCE, external_id: ids).pluck(:external_id).to_set
      ordered.reject { |row| existing.include?(external_id_for(row)) }
    end

    def eligible_destination?(destination)
      destination.present? && destination.family_id == family_id &&
        ACCOUNT_TYPES.include?(destination.accountable_type)
    end

    def compatible?(destination, parsed)
      eligible_destination?(destination) && destination.currency == parsed.fetch("currency")
    end
end

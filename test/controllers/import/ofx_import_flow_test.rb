require "test_helper"

class Import::OfxImportFlowTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:depository)
  end

  test "uploads, cleans and confirms an OFX file in the import wizard" do
    get new_import_url
    assert_response :success
    assert_select "a[href=?]", new_import_path(type: "TransactionImport"), text: "Import transactions"
    assert_select "button", text: "Upload OFX or QFX", count: 0

    assert_no_difference "Import.count" do
      get new_import_url(type: "TransactionImport", account_id: @account.id)
    end
    assert_response :success
    assert_select "button", text: "Upload CSV"
    assert_select "button", text: "Copy & Paste CSV"
    assert_select "button", text: "Upload OFX or QFX"
    assert_select "form[action=?]", imports_path, count: 3

    import = nil
    assert_no_difference "TransactionImport.count" do
      import = start_ofx(@account)
    end
    assert_redirected_to import_upload_url(import)
    follow_redirect!
    assert_select 'input[type=file][accept=".ofx,.qfx"]'
    assert_select 'textarea[name="import[raw_file_str]"]', 0
    assert_select "option[selected][value=?]", @account.id
    assert_select "a[href=?]", new_import_path(type: "TransactionImport", account_id: @account.id)

    assert_no_difference "@account.entries.count" do
      upload(import, @account)
      assert_redirected_to import_clean_url(import)
      follow_redirect!
      assert_response :success
      assert_select "input[value='Coffee & Tea']"
      assert_select "a[href=?]", import_upload_path(import), minimum: 2

      get import_url(import)
      assert_match "0 transactions already imported", response.body
    end

    assert_difference "@account.entries.count", 2 do
      perform_enqueued_jobs(only: ImportJob) do
        post publish_import_url(import)
      end
    end
    assert_redirected_to import_url(import)
    assert import.reload.complete?
    assert_nil import.raw_file_str
    refute_includes import.extracted_data.to_json, "test-account-001"
  end

  test "does not accept an account the uploader cannot write to" do
    sign_in users(:family_member)
    import = OfxImport.create!(family: @user.family)

    upload(import, accounts(:credit_card), "card.qfx")

    assert_response :unprocessable_entity
    assert_not import.reload.uploaded?
  end

  test "a failed upload keeps the OFX draft and selected destination" do
    card = accounts(:credit_card)
    card.update!(currency: "CAD")
    import = start_ofx(@account)

    assert_no_difference "Import.count" do
      upload(import, card)
    end

    assert_response :unprocessable_entity
    assert_not import.reload.uploaded?
    assert_includes response.body, "The file and destination account use different currencies"
    assert_select "option[selected][value=?]", card.id
    assert_select "form[action=?]", import_upload_path(import)
  end

  test "shows a nonblocking warning at preview and confirmation for a mismatched type" do
    card = accounts(:credit_card)
    import = start_ofx(card)
    upload(import, card)
    assert_redirected_to import_clean_url(import)
    follow_redirect!
    assert_includes response.body, "Account types differ"
    assert_includes response.body, "The file reports a checking account"

    get import_url(import)
    assert_includes response.body, "Account types differ"

    assert_difference "card.entries.count", 2 do
      perform_enqueued_jobs(only: ImportJob) { post publish_import_url(import) }
    end
    assert import.reload.complete?
  end

  test "imports a credit-line OFX into an existing liability account without a warning" do
    liability = accounts(:other_liability)
    import = start_ofx(liability)
    follow_redirect!
    assert_select "option[selected][value=?]", liability.id

    upload(import, liability, "credit-line.ofx")
    assert_redirected_to import_clean_url(import)
    follow_redirect!
    refute_includes response.body, "Account types differ"
    assert_select "input[value='Credit line draw']"
  end

  test "imports a credit-line OFX into a selected credit card without a warning" do
    card = accounts(:credit_card)
    import = start_ofx(card)

    upload(import, card, "credit-line.ofx")
    assert_redirected_to import_clean_url(import)
    follow_redirect!
    refute_includes response.body, "Account types differ"
    assert_select "input[value='Credit line draw']"

    get import_url(import)
    assert_response :success
    refute_includes response.body, "Account types differ"

    assert_difference "card.entries.count", 2 do
      perform_enqueued_jobs(only: ImportJob) { post publish_import_url(import) }
    end
    assert import.reload.complete?
  end

  test "QFX uses a separate draft and leaves existing CSV imports alone" do
    csv = TransactionImport.create!(family: @user.family, raw_file_str: "Date,Amount\n2026-01-01,1\n")
    card = accounts(:credit_card)
    import = start_ofx(card)

    upload(import, card, "card.qfx")
    assert_redirected_to import_clean_url(import)
    assert_equal card, import.reload.account
    assert csv.reload.uploaded?
  end

  test "a CSV upload cannot change import format through the tab parameter" do
    csv = TransactionImport.create!(family: @user.family)

    assert_no_difference "OfxImport.count" do
      patch import_upload_url(csv, tab: "ofx-upload"), params: { import: {
        raw_file_str: "Date,Amount\n2026-01-01,1\n",
        col_sep: ",",
        account_id: @account.id
      } }
    end

    assert_redirected_to import_configuration_url(csv, template_hint: true)
    assert csv.reload.uploaded?
  end

  test "choosing Paste CSV opens the CSV draft on the paste tab" do
    post imports_url, params: { import: { type: "TransactionImport", upload_method: "paste", account_id: @account.id } }

    import = @user.family.imports.where(type: "TransactionImport", account: @account).ordered.first
    assert_redirected_to import_upload_url(import, tab: "csv-paste")
  end

  private
    def start_ofx(account)
      assert_difference "OfxImport.count", 1 do
        post imports_url, params: { import: { type: "OfxImport", account_id: account.id } }
      end
      @user.family.imports.where(type: "OfxImport").sole
    end

    def upload(import, account, filename = "bank.ofx")
      patch import_upload_url(import), params: { import: {
        account_id: account.id,
        import_file: file_fixture_upload("imports/#{filename}", "application/octet-stream")
      } }
    end
end

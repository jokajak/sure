require "test_helper"

class Import::OfxImportFlowTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:depository)
  end

  test "uploads, cleans and confirms an OFX file in the import wizard" do
    get new_import_url
    assert_response :success
    assert_select 'form[action*="TransactionImport"]', 1
    assert_select 'form[action*="OfxImport"]', 0

    drafts = @user.family.imports.where(type: "TransactionImport")
    existing_ids = drafts.ids
    assert_difference "TransactionImport.count", 1 do
      post imports_url, params: { import: { type: "TransactionImport" } }
    end
    draft = drafts.where.not(id: existing_ids).sole
    assert_redirected_to import_upload_url(draft)
    follow_redirect!
    assert_match "Upload OFX or QFX", response.body
    assert_select 'input[type="file"][id="import_import_file_csv"]'
    assert_select 'textarea[name="import[raw_file_str]"]'
    assert_select "form[action=?]", import_upload_path(draft, tab: "ofx-upload") do
      assert_select 'input[type=file][accept=".ofx,.qfx"]'
      assert_select 'select[name="import[account_id]"]'
    end

    import = nil
    assert_no_difference "@account.entries.count" do
      assert_difference "OfxImport.count", 1 do
        upload(draft, @account, tab: "ofx-upload")
      end
      import = @user.family.imports.where(type: "OfxImport").sole
      assert_not Import.exists?(draft.id)
      assert_redirected_to import_clean_url(import)
      follow_redirect!
      assert_response :success
      assert_select "input[value='Coffee & Tea']"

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

  test "a rejected upload stays in the transaction wizard without creating an OFX draft" do
    draft = TransactionImport.create!(family: @user.family)

    assert_no_difference "OfxImport.count" do
      upload(draft, @account, "card.qfx", tab: "ofx-upload")
    end

    assert_response :unprocessable_entity
    assert_select "form[action=?]", import_upload_path(draft, tab: "ofx-upload") do
      assert_select 'input[type=file][accept=".ofx,.qfx"]'
    end
    assert_not draft.reload.uploaded?
  end

  test "an existing CSV draft is preserved when the user uploads a QFX instead" do
    draft = TransactionImport.create!(family: @user.family, raw_file_str: "Date,Amount\n2026-01-01,1\n")
    card = accounts(:credit_card)

    upload(draft, card, "card.qfx", tab: "ofx-upload")

    import = @user.family.imports.where(type: "OfxImport").sole
    assert_redirected_to import_clean_url(import)
    assert_equal card, import.account
    assert draft.reload.uploaded?
  end

  private
    def upload(import, account, filename = "bank.ofx", tab: nil)
      patch import_upload_url(import, tab: tab), params: { import: {
        account_id: account.id,
        import_file: file_fixture_upload("imports/#{filename}", "application/octet-stream")
      } }
    end
end

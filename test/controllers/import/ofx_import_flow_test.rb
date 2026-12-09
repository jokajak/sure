require "test_helper"

class Import::OfxImportFlowTest < ActionDispatch::IntegrationTest
  setup do
    sign_in @user = users(:family_admin)
    @account = accounts(:depository)
  end

  test "uploads, cleans and confirms an OFX file in the import wizard" do
    get new_import_url
    assert_response :success
    assert_select 'form[action*="OfxImport"]'

    assert_difference "OfxImport.count", 1 do
      post imports_url, params: { import: { type: "OfxImport" } }
    end
    import = @user.family.imports.where(type: "OfxImport").sole
    assert_redirected_to import_upload_url(import)
    follow_redirect!
    assert_select 'input[type=file][accept=".ofx,.qfx"]'
    assert_select 'select[name="import[account_id]"]'

    assert_no_difference "@account.entries.count" do
      upload(import, @account)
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

  private
    def upload(import, account, filename = "bank.ofx")
      patch import_upload_url(import), params: { import: {
        account_id: account.id,
        import_file: file_fixture_upload("imports/#{filename}", "application/octet-stream")
      } }
    end
end

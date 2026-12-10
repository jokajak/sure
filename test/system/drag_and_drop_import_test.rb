require "application_system_test_case"

class DragAndDropImportTest < ApplicationSystemTestCase
  setup do
    sign_in users(:family_admin)
  end

  test "upload csv via hidden input on transactions index" do
    visit transactions_path

    assert_selector "#transactions[data-controller*='drag-and-drop-import']"

    # We can't easily simulate a true native drag-and-drop in headless chrome via Capybara without complex JS.
    # However, we can verify that the hidden form exists and works when a file is "dropped" (input populated).
    # The Stimulus controller's job is just to transfer the dropped file to the input and submit.

    file_path = file_fixture("imports/transactions.csv")

    # Manually make form and input visible
    execute_script("
      var form = document.querySelector('form[action=\"#{imports_path}\"]');
      form.classList.remove('hidden');
      var input = document.querySelector('input[name=\"import[import_file]\"]');
      input.classList.remove('hidden');
      input.style.display = 'block';
    ")

    attach_file "import[import_file]", file_path

    # Submit the form manually since we bypassed the 'drop' event listener which triggers submit
    find("form[action='#{imports_path}']").evaluate_script("this.requestSubmit()")

    # Redirect lands on configuration step; flash may not be visible in CI
    assert_text "Configure your import"
  end

  test "dropping on Paste CSV cancels browser navigation without starting an upload" do
    visit new_import_path(type: "TransactionImport")
    click_on "Copy & Paste CSV"
    assert_selector "textarea[name='import[raw_file_str]']"

    assert drop_file("transactions.csv", "text/csv")
    assert_selector "textarea[name='import[raw_file_str]']"
    assert_equal 0, evaluate_script("document.querySelector('#import_import_file_csv').files.length")
  end

  test "dropping a QFX selects it in the OFX wizard without starting an import" do
    visit new_import_path(type: "TransactionImport")
    click_on "Upload OFX or QFX"
    assert_selector "#import_import_file"

    assert drop_file("CARD.QFX", "application/octet-stream")
    assert_equal "CARD.QFX", evaluate_script("document.querySelector('#import_import_file').files[0].name")
    assert_button "Preview import"
  end

  private
    def drop_file(name, type)
      evaluate_script(<<~JS, name, type)
        (() => {
          const dataTransfer = new DataTransfer()
          dataTransfer.items.add(new File(["synthetic"], arguments[0], { type: arguments[1] }))
          const dragover = new DragEvent("dragover", { dataTransfer, bubbles: true, cancelable: true })
          const drop = new DragEvent("drop", { dataTransfer, bubbles: true, cancelable: true })
          document.dispatchEvent(dragover)
          document.dispatchEvent(drop)
          return dragover.defaultPrevented && drop.defaultPrevented
        })()
      JS
    end
end

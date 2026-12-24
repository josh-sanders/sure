require "application_system_test_case"
require Rails.root.join("test/support/paperless_test_helper").to_s

class PaperlessTest < ApplicationSystemTestCase
  include PaperlessTestHelper

  setup do
    sign_in users(:family_admin)
    stub_paperless_dns
    stub_request(:get, "#{PAPERLESS_URL}/api/ui_settings/").to_return(paperless_json(user: { is_superuser: false }))
    stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including({}))
      .to_return(paperless_json(count: 2, results: [ paperless_document(1, filename: "Everyday 2026-01.pdf", title: "Everyday account January"),
                                                     paperless_document(2, filename: "receipt.jpg", title: "Hardware shop") ]))
    stub_paperless_document(1, filename: "Everyday 2026-01.pdf")
  end

  test "connects Paperless and adds a statement from it" do
    visit account_statements_path
    fill_in I18n.t("paperless_connections.paperless_connection.url_label"), with: PAPERLESS_URL
    fill_in I18n.t("paperless_connections.paperless_connection.token_label"), with: PAPERLESS_TOKEN
    click_on I18n.t("paperless_connections.paperless_connection.connect")
    assert_text "Sure can see 2 documents"
    screenshots "settings", at: "#paperless_connection"

    visit account_statements_path
    screenshots "vault"
    click_on I18n.t("account_statements.form.add_from_paperless")
    within "dialog" do
      assert_text "Everyday account January"
      assert_text I18n.t("paperless_documents.index.unsupported")
      screenshots "picker"
      click_on I18n.t("paperless_documents.index.add")
    end

    assert_text I18n.t("paperless_documents.create.success")
    assert_text "Everyday 2026-01.pdf"
    screenshots "statement"
  end

  test "turns on saving, uploads a statement and shows why Paperless didn't take it" do
    connect_paperless(users(:family_admin).family)
    stub_request(:get, "#{PAPERLESS_URL}/api/ui_settings/")
      .to_return(paperless_json(user: { is_superuser: false }, permissions: %w[add_document view_paperlesstask delete_document]))

    visit account_statements_path
    find("label[for=paperless_connection_save_new_statements]").click
    assert_text I18n.t("paperless_connections.options.success")
    find("label[for=paperless_connection_delete_documents]").click
    assert_selector "#paperless_connection_delete_with_family:not([disabled])", visible: :all

    visit account_statements_path
    stub_paperless_tags("sure")
    stub_request(:post, "#{PAPERLESS_URL}/api/tags/").to_return(paperless_json(id: 5, name: "sure").merge(status: 201))
    fill_in I18n.t("paperless_connections.upload_tag.label"), with: "sure\t"
    assert_text I18n.t("paperless_connections.upload_tag.not_found")
    screenshots "tag", at: "#paperless_upload_tag"
    click_on I18n.t("paperless_connections.upload_tag.create")
    assert_text I18n.t("paperless_connections.create_tag.success")
    screenshots "options", at: "#paperless_connection"

    file = uploaded_file(filename: "a.csv", content_type: "text/csv", content: "a,b\n1,2\n")
    user = User.find(users(:family_admin).id)
    statement = AccountStatement.create_from_upload!(family: user.family, account: nil, file:, uploader: user)
    visit account_statement_path(statement)
    assert_text I18n.t("account_statements.file_status.uploading")

    statement.paperless_link.wait_for_paperless!
    visit account_statement_path(statement)
    assert_text I18n.t("account_statements.file_status.waiting_hint")
    screenshots "waiting"

    statement.paperless_link.fail!("rejected")
    visit account_statement_path(statement)
    assert_text I18n.t("paperless.errors.rejected")
    screenshots "upload-failed"
    click_on I18n.t("account_statements.show.retry_upload")
    assert_text I18n.t("account_statements.retry_upload.success")
  end

  private
    # PAPERLESS_SCREENSHOTS=dir keeps desktop and phone pictures for a review.
    def screenshots(name, at: nil)
      return unless (dir = ENV["PAPERLESS_SCREENSHOTS"])

      { desktop: [ 1400, 1000 ], phone: [ 390, 844 ] }.each do |size, (width, height)|
        page.driver.browser.manage.window.resize_to(width, height)
        page.execute_script("document.querySelector(arguments[0]).scrollIntoView({ block: 'center' })", at) if at
        sleep 0.4
        page.save_screenshot(File.join(dir, "#{name}-#{size}.png"))
      end
      reset_viewport
    end
end

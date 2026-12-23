require "application_system_test_case"
require Rails.root.join("test/support/paperless_test_helper").to_s

class Settings::DocumentStorageTest < ApplicationSystemTestCase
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
    visit settings_document_storage_path
    fill_in I18n.t("settings.document_storages.show.url_label"), with: PAPERLESS_URL
    fill_in I18n.t("settings.document_storages.show.token_label"), with: PAPERLESS_TOKEN
    click_on I18n.t("settings.document_storages.show.connect")
    assert_text "Sure can see 2 documents"
    screenshots "settings"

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

  private
    # PAPERLESS_SCREENSHOTS=dir keeps desktop and phone pictures for a review.
    def screenshots(name)
      return unless (dir = ENV["PAPERLESS_SCREENSHOTS"])

      { desktop: [ 1400, 1000 ], phone: [ 390, 844 ] }.each do |size, (width, height)|
        page.driver.browser.manage.window.resize_to(width, height)
        sleep 0.4
        page.save_screenshot(File.join(dir, "#{name}-#{size}.png"))
      end
      reset_viewport
    end
end

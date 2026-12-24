require "test_helper"
require Rails.root.join("test/support/paperless_test_helper").to_s

class PaperlessConnection::SearchTest < ActiveSupport::TestCase
  include PaperlessTestHelper

  setup do
    @admin = users(:family_admin)
    @connection = connect_paperless(@admin.family)
  end

  test "spells out the operator and sends no query syntax" do
    request = stub_paperless_search("total AND not AND fees AND 2024", paperless_document(1, content: "fees"))
    hits("total NOT fees: \"(2024\"")
    assert_requested request
  end

  test "falls back to any of the words" do
    stub_paperless_search("income AND banana")
    stub_paperless_search("income OR banana", paperless_document(1, content: "Income 100"))
    assert_equal [ "Income 100" ], hits("income banana").pluck(:content)
  end

  test "a query without words asks for nothing" do
    assert_empty hits(" ?! ")
    assert_not_requested :any, /paperless/
  end

  test "cuts the passage where the words are" do
    text = "x " * 5_000 + "Mortgage interest 1,234.56" + " y" * 5_000
    stub_paperless_search("mortgage AND interest", paperless_document(1, content: text))

    content = hits("mortgage interest").first[:content]
    assert_includes content, "Mortgage interest 1,234.56"
    assert_equal PaperlessConnection::Search::PASSAGE_CHARS, content.length
  end

  test "documents without a statement are for statement managers only" do
    stub_paperless_search("rent", paperless_document(1, content: "rent"))

    assert_equal 1, hits("rent").size
    assert_empty hits("rent", user: users(:intro_user).tap { _1.update!(family: @admin.family, role: :guest) })
  end

  test "a linked document follows its account" do
    shared = link(1, accounts(:depository))
    link(2, accounts(:other_asset))
    stub_paperless_search("rent", paperless_document(2, content: "rent private"), paperless_document(1, content: "rent shared"))

    assert_equal 2, hits("rent").size
    member_hits = hits("rent", user: users(:family_member), max_results: 1)
    assert_equal [ [ "rent shared", shared.id ] ], member_hits.map { _1.values_at(:content, :account_statement_id) }
  end

  test "an unfinished or failed upload's document follows its statement until they're linked" do
    @connection.update!(save_new_statements: true)
    file = uploaded_file(filename: "private.csv", content_type: "text/csv", content: "a,b\n1,2\n")
    statement = AccountStatement.create_from_upload!(family: @admin.family, account: accounts(:other_asset), file:, uploader: @admin)
    stub_paperless_search("rent", paperless_document(1, content: "rent private", filename: "private.csv"), paperless_document(2, content: "rent"))

    %w[pending failed].each do |status|
      statement.paperless_link.update!(status:)
      assert_equal [ "rent private", "rent" ], hits("rent").pluck(:content)
      assert_equal [ "rent" ], hits("rent", user: users(:family_member)).pluck(:content), status
    end
  end

  test "the picker lists the latest documents, or those matching, with their statements" do
    statement = link(1, accounts(:depository))
    latest = stub_request(:get, "#{PAPERLESS_URL}/api/documents/").with(query: hash_including("ordering" => "-added"))
      .to_return(paperless_json(count: 2, results: [ paperless_document(2), paperless_document(1) ]))
    stub_paperless_search("rent", paperless_document(2))
    search = PaperlessConnection::Search.new(@connection, user: @admin)

    assert_equal [ [ 2, nil ], [ 1, statement ] ], search.documents("").map { |document, linked| [ document.id, linked ] }
    assert_requested latest
    assert_equal [ 2 ], search.documents("rent").map { _1.first.id }
  end

  private
    def hits(query, user: @admin, max_results: 10) = PaperlessConnection::Search.new(@connection, user:).hits(query, max_results:)

    def link(id, account)
      stub_paperless_document(id)
      AccountStatement.create_from_paperless!(family: @admin.family, account:, document_id: id, uploader: @admin)
    end
end

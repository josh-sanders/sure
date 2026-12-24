# frozen_string_literal: true

# Searches a family's Paperless by keyword. For the assistant it cuts out the passages that match,
# because Paperless's own excerpts are too short to answer from. Paperless decides what
# Sure's user can see; what this person may read is decided here, on the way out.
class PaperlessConnection::Search
  # More documents than will be shown: a withheld one must not use up the caller's limit.
  CANDIDATES = 50
  PASSAGE_CHARS = 2_000
  LEAD_CHARS = 200

  def initialize(connection, user:)
    @connection = connection
    @user = user
  end

  def hits(query, max_results:)
    words = words_in(query)
    return [] if words.empty?

    readable(matching(words)).first(max_results).map do |document, statement|
      { content: passage(document.content, words), filename: document.filename.presence || document.title,
        source: "paperless", account_statement_id: statement&.id }.compact
    end
  end

  # For picking a document: those matching the query, or the latest added, each with its statement.
  def documents(query)
    words = words_in(query)
    readable(words.any? ? matching(words, with_text: false) : @connection.with_client { _1.documents(limit: CANDIDATES) })
  end

  private
    # Letters and digits only, in lower case, so nothing in a question reads as query syntax
    # (an operator, a field name, a quote). Repeats add nothing.
    def words_in(query) = query.to_s.downcase.scan(/[\p{L}\p{M}\p{N}]+/).uniq.first(20)

    # Every word first, then any of them: a question carries words the document doesn't.
    # The operator is written out because releases differ on what plain words mean.
    def matching(words, with_text: true)
      %w[AND OR].each do |operator|
        found = @connection.with_client { _1.documents(query: words.join(" #{operator} "), limit: CANDIDATES, with_text:) }
        return found if found.any? || words.one?
      end
      []
    end

    # Each document with its statement, if it has one. A document without a statement follows the
    # vault's inbox: admins and members only.
    def readable(documents)
      links = @connection.paperless_links.where(document_id: documents.map(&:id)).includes(:account_statement).index_by(&:document_id)
      viewable = AccountStatement.viewable_by(@user).where(id: links.values.map(&:account_statement_id)).ids.to_set
      withheld = AccountStatement.statement_manager?(@user) ? withheld_filenames(documents) : documents.map(&:filename)

      documents.filter_map do |document|
        statement = links[document.id]&.account_statement
        [ document, statement ] if statement ? viewable.include?(statement.id) : !document.filename.in?(withheld)
      end
    end

    # Paperless may have filed an upload before Sure knows its document, or although Sure counts it
    # as failed. Until they are linked, the filename is all that tells whose document it is.
    def withheld_filenames(documents)
      AccountStatement.joins(:paperless_link).merge(@connection.paperless_links.unfinished)
        .where(filename: documents.map(&:filename)).where.not(id: AccountStatement.viewable_by(@user).select(:id)).pluck(:filename)
    end

    # The stretch of text holding the most different search words, starting a little before them.
    def passage(text, words)
      return text if text.length <= PASSAGE_CHARS

      window, best_size, best_start = [], 0, 0
      text.scan(/#{Regexp.union(words).source}/i) do |word|
        window << [ $~.begin(0), word.downcase ]
        window.shift while window.last.first - window.first.first > PASSAGE_CHARS - 2 * LEAD_CHARS
        size = window.map(&:last).uniq.size
        best_size, best_start = size, window.first.first if size > best_size
      end
      text[[ best_start - LEAD_CHARS, 0 ].max, PASSAGE_CHARS]
    end
end

# frozen_string_literal: true

# A family's Paperless-ngx server, where its statements can live instead of in Sure. Sure signs in
# as a Paperless user of its own, and Paperless's permissions decide which documents Sure sees.
class PaperlessConnection < ApplicationRecord
  include Encryptable

  encrypts :token if encryption_ready?

  belongs_to :family
  has_many :paperless_links, dependent: :destroy

  # People paste the API's address as often as the server's.
  normalizes :url, with: ->(url) { url.strip.sub(%r{(/api)?/*\z}, "") }

  validates :url, presence: true
  validate :url_is_plain_http

  def connected? = token.present?

  # Saves a new address or token only once Paperless accepts it. A blank token keeps the stored
  # one, except for a new address, which must never be sent another server's token.
  def connect(url:, token: nil)
    self.url = url
    if token.present?
      self.token = token.strip
    elsif url_changed?
      self.token = nil
    end
    return false unless valid?
    return errors.add(:token, :blank) && false unless connected?

    transaction do
      # No document is linked while the address changes: PaperlessLink waits for this lock, then refuses.
      self.class.lock("FOR NO KEY UPDATE").find(id) if persisted? && url_changed?

      status = client.check
      return errors.add(:url, :different_server) && false if url_changed? && !holds_linked_documents?

      record_status(status)
      save
    end
  rescue Provider::Paperless::Error => e
    errors.add(:base, e.user_message)
    false
  end

  def recheck
    with_client { record_status(_1.check) }
    save!
  end

  # Links stay, so connecting again brings the files back.
  def disconnect! = update!(token: nil, last_error: nil, verified_at: nil)

  # Every call to Paperless goes through here, so a connection that stops working shows on the
  # settings page and in the debug log, once per outage.
  def with_client
    raise Provider::Paperless::NotConnected unless connected?

    begin
      yield(client).tap { clear_failure }
    rescue *Provider::Paperless::CONNECTION_ERRORS => e
      record_failure(e)
      raise
    rescue Provider::Paperless::Error
      # Paperless answered, so the connection works.
      clear_failure
      raise
    end
  end

  def last_error_message = last_error && I18n.t("paperless.errors.#{last_error}")

  private
    def client = Provider::Paperless.new(url:, token:)

    def record_status(status)
      assign_attributes(document_count: status.document_count, superuser: status.superuser, verified_at: Time.current, last_error: nil)
    end

    def clear_failure
      update_columns(last_error: nil) if last_error
    end

    def record_failure(error)
      return if last_error == error.class.key

      update_columns(last_error: error.class.key)
      DebugLogEntry.capture(category: "documents", level: "warn", message: "Paperless connection failed: #{error.message}",
                            source: self.class.name, provider_key: "paperless", family:, metadata: { error: error.class.key })
    end

    # Document IDs mean something on one server only: at a new address, every linked document
    # must still be its statement's file. Documents deleted from Paperless can't show either way,
    # and one edited there since still has the statement's file as an earlier version.
    def holds_linked_documents?
      linked = paperless_links.joins(:account_statement).pluck(:document_id, "account_statements.content_sha256").to_h
      return true if linked.empty?

      found = client.checksums(linked.keys)
      found.any? && found.all? { |document_id, checksums| linked[document_id].in?(checksums) }
    end

    def url_is_plain_http
      return if url.blank?

      uri = URI.parse(url)
      errors.add(:url, :invalid) unless uri.is_a?(URI::HTTP) && uri.host.present? && !uri.userinfo && !uri.query && !uri.fragment
    rescue URI::InvalidURIError
      errors.add(:url, :invalid)
    end
end

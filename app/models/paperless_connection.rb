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
  validate :paperless_allows_options, on: :options

  # What Sure's Paperless user needs before a family can turn an option on.
  OPTION_PERMISSIONS = {
    save_new_statements: %w[add_document view_paperlesstask],
    delete_documents: %w[delete_document]
  }.freeze

  def connected? = token.present?

  def saves_new_statements? = connected? && save_new_statements?

  # Whether deleting a statement also moves its document to the trash. A statement moves with its
  # account when someone changes household; its document stays the first family's.
  def deletes_document_of?(statement) = connected? && delete_documents? && statement.family_id == family_id

  # Whose documents go to the trash when the family is deleted or reset.
  def links_deleted_with_family
    return PaperlessLink.none unless connected? && delete_documents? && delete_with_family?

    paperless_links.where.not(document_id: nil).joins(:account_statement).where(account_statements: { family_id: })
  end

  # Collected in the transaction that deletes the statements, and locked until it ends, so none of
  # them can move to another household in between.
  def documents_deleted_with_family
    links_deleted_with_family.lock.pluck(:document_id, "account_statements.content_sha256")
  end

  def holds?(document_id, statement)
    with_client { _1.metadata(document_id) }.checksum == statement.content_sha256
  end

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

      find_tag_at_new_address if url_changed? && upload_tag_id
      record_status(status)
      save
    end
  rescue Provider::Paperless::Error => e
    errors.add(:base, e.user_message)
    false
  end

  def change_options(options)
    assign_attributes(options)
    self.delete_with_family = false unless delete_documents?
    save(context: :options)
  end

  # Sets the tag that every upload gets, or none for a blank name. When Paperless has no such tag,
  # or refuses, the earlier one stays and this returns false; the errors say why, if it refused.
  def choose_tag(name, create: false)
    name = name.to_s.strip
    tag = with_client { _1.find_tag(name) || (_1.create_tag(name) if create) } if name.present?
    return false if name.present? && tag.nil?

    update!(upload_tag_id: tag&.id, upload_tag_name: tag&.name)
  rescue Provider::Paperless::Forbidden
    errors.add(:base, :missing_permissions, permissions: permission_names([ create ? "add_tag" : "view_tag" ])) && false
  rescue Provider::Paperless::Error => e
    errors.add(:base, e.user_message) && false
  end

  def recheck
    with_client { record_status(_1.check) }
    save!
  end

  # Links stay, so connecting again brings the files back.
  def disconnect! = update!(token: nil, last_error: nil, verified_at: nil)

  # Calls go through here, so a connection that stops working shows on the settings page and in the
  # debug log, once per outage. Trash can't: the connection may be deleted by then.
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

  def client = Provider::Paperless.new(url:, token:)

  def last_error_message = last_error && I18n.t("paperless.errors.#{last_error}")

  private
    # A tag's ID means something on one server only, so its name decides. Without one there, uploads aren't tagged.
    def find_tag_at_new_address
      tag = client.find_tag(upload_tag_name)
      assign_attributes(upload_tag_id: tag&.id, upload_tag_name: tag&.name)
    rescue Provider::Paperless::Forbidden
      assign_attributes(upload_tag_id: nil, upload_tag_name: nil)
    end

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

    def linked_documents = paperless_links.where.not(document_id: nil)

    # Document IDs mean something on one server only: at a new address, every linked document
    # must still be its statement's file. Documents deleted from Paperless can't show either way,
    # and one edited there since still has the statement's file as an earlier version.
    def holds_linked_documents?
      linked = linked_documents.joins(:account_statement).pluck(:document_id, "account_statements.content_sha256").to_h
      return true if linked.empty?

      found = client.checksums(linked.keys)
      found.any? && found.all? { |document_id, checksums| linked[document_id].in?(checksums) }
    end

    def paperless_allows_options
      needed = OPTION_PERMISSIONS.select { |option, _| will_save_change_to_attribute?(option, to: true) }.values.flatten
      return if needed.empty?

      missing = needed - with_client(&:permissions)
      errors.add(:base, :missing_permissions, permissions: permission_names(missing)) if missing.any?
    rescue Provider::Paperless::Forbidden
      errors.add(:base, :missing_permissions, permissions: permission_names([ "view_uisettings" ]))
    rescue Provider::Paperless::Error => e
      errors.add(:base, e.user_message)
    end

    def permission_names(permissions) = permissions.map { I18n.t("paperless.permissions.#{_1}") }.to_sentence

    def url_is_plain_http
      return if url.blank?

      uri = URI.parse(url)
      errors.add(:url, :invalid) unless uri.is_a?(URI::HTTP) && uri.host.present? && !uri.userinfo && !uri.query && !uri.fragment
    rescue URI::InvalidURIError
      errors.add(:url, :invalid)
    end
end

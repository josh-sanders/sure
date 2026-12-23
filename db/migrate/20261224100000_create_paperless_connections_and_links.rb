class CreatePaperlessConnectionsAndLinks < ActiveRecord::Migration[8.1]
  def change
    create_table :paperless_connections, id: :uuid do |t|
      t.references :family, type: :uuid, null: false, foreign_key: true, index: { unique: true }
      t.string :url, null: false
      t.text :token
      t.integer :document_count
      t.boolean :superuser, null: false, default: false
      t.string :last_error
      t.datetime :verified_at
      t.timestamps
    end

    create_table :paperless_links, id: :uuid do |t|
      t.references :paperless_connection, type: :uuid, null: false, foreign_key: true, index: false
      t.references :account_statement, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: { unique: true }
      t.bigint :document_id, null: false
      t.string :status, null: false, default: "ready"
      t.timestamps
      t.index [ :paperless_connection_id, :document_id ], unique: true, name: "index_paperless_links_on_connection_and_document"
    end
  end
end

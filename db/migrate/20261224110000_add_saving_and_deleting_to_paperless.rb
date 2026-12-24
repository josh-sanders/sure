class AddSavingAndDeletingToPaperless < ActiveRecord::Migration[8.1]
  def change
    change_table :paperless_connections, bulk: true do |t|
      t.boolean :save_new_statements, null: false, default: false
      t.boolean :reuse_identical_files, null: false, default: true
      t.boolean :delete_documents, null: false, default: false
      t.boolean :delete_with_family, null: false, default: false
      t.bigint :upload_tag_id
      t.string :upload_tag_name
    end

    change_table :paperless_links, bulk: true do |t|
      t.string :task_id
      t.datetime :submitted_at
      t.string :error
    end
    change_column_null :paperless_links, :document_id, true
  end
end

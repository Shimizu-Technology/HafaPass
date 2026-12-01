# frozen_string_literal: true

class IndexAdmissionManifestsForPruning < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def up
    add_index :admission_manifests, [:expires_at, :event_id],
      name: "index_admission_manifests_on_expires_at_and_event_id",
      algorithm: :concurrently, if_not_exists: true
    add_index :admission_actions, [:event_id, :manifest_version],
      where: "manifest_version IS NOT NULL",
      name: "index_admission_actions_on_event_id_and_manifest_version",
      algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :admission_actions,
      name: "index_admission_actions_on_event_id_and_manifest_version",
      algorithm: :concurrently, if_exists: true
    remove_index :admission_manifests,
      name: "index_admission_manifests_on_expires_at_and_event_id",
      algorithm: :concurrently, if_exists: true
  end
end

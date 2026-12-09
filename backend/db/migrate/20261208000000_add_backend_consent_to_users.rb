class AddBackendConsentToUsers < ActiveRecord::Migration[8.1]
  def change
    add_column :users, :consent_at, :datetime
    add_column :users, :consent_version, :string
    add_column :users, :consent_recorded_at, :datetime
  end
end

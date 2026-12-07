# Be sure to restart your server when you modify this file.

# Configure parameters to be partially matched (e.g. passw matches password) and filtered from the log file.
# Use this to limit dissemination of sensitive information.
# See the ActiveSupport::ParameterFilter documentation for supported notations and behaviors.
Rails.application.config.filter_parameters += [
  :credential, :contact_name, :guest_name, :checkout_url, :qr_code, :passw, :email, :buyer_email, :reference, :phone, :secret, :token, :authorization, :_key, :crypt, :salt,
  :certificate, :code, :verification_code, :otp, :ssn, :tin, :tax_information,
  :card_number, :account_number, :bank_account_number, :note, :cvv, :cvc, :file, :csv_file, :upload, :mapping, :accepted_statuses, :display_name, :member_id, :registration_number, :reference_value, :contact_hold_digest, :attendee_assignments, :recipients, :registration_answers, :answer_value, /\Abody\z/, :"X-Preview-Token", :"HTTP_X_PREVIEW_TOKEN", :"X-Waiting-Room-Id", :"HTTP_X_WAITING_ROOM_ID"
]

# frozen_string_literal: true

# A ticket type a promo or access code applies to (and, for an access code,
# unlocks when hidden). A code with none applies to every ticket type.
class PromoCodeTicketType < ApplicationRecord
  belongs_to :promo_code
  belongs_to :ticket_type

  validates :ticket_type_id, uniqueness: { scope: :promo_code_id }
end

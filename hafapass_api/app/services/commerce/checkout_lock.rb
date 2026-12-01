# frozen_string_literal: true

module Commerce
  module CheckoutLock
    class Busy < StandardError; end

    CODE = "checkout_busy"
    MESSAGE = "Checkout is busy. Please try again."
    RETRY_AFTER_SECONDS = 1
    DEFAULT_TIMEOUT_MS = 1_500

    def self.with_timeout
      connection = Order.connection
      previous = connection.select_value("SHOW lock_timeout")
      timeout = Integer(ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"], exception: false)
      timeout = DEFAULT_TIMEOUT_MS unless timeout&.between?(1, 60_000)
      connection.execute("SET LOCAL lock_timeout = #{connection.quote("#{timeout}ms")}")
      result = yield
      connection.execute("SET LOCAL lock_timeout = #{connection.quote(previous)}")
      result
    rescue ActiveRecord::LockWaitTimeout
      # PostgreSQL aborts the transaction on SQLSTATE 55P03. Let it roll back
      # before clearing a checkout lease or issuing any more SQL.
      raise Busy, MESSAGE
    end
  end
end

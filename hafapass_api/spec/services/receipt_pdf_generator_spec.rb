require "rails_helper"

RSpec.describe ReceiptPdfGenerator do
  let(:event) do
    create(:event, :published, title: PdfCjkHelpers::MIXED, starts_at: Time.utc(2026, 10, 12, 8), age_restriction: "twenty_one_plus")
  end
  let(:ticket_type) { create(:ticket_type, event: event, name: "#{PdfCjkHelpers::HIRAGANA} #{PdfCjkHelpers::KATAKANA} #{PdfCjkHelpers::KANJI}") }
  let(:order) do
    create(:order, event: event, locale: "ja", buyer_name: "山田 #{PdfCjkHelpers::LONG_CJK}",
      completed_at: Time.utc(2026, 10, 1, 4, 30))
  end
  let!(:order_item) { create(:order_item, order: order, ticket_type: ticket_type, quantity: 2, unit_price_cents: 2500) }
  let(:ja_receipt) do
    { emails: { receipt: {
      title: "HåfaPass 購入#{PdfCjkHelpers::KANJI}",
      order_number: "注文番号：%{reference}",
      order_date: "注文日：%{date}",
      event: "イベント：%{title} · %{date}",
      line_item: "%{name} × %{quantity}（単価 %{unit}）：%{amount}",
      subtotal: "小計：%{amount}",
      service_fee: "サービス料：%{amount}",
      total_paid: "お支払い合計：%{amount}",
      payment_method: "お支払い方法：%{method}",
      not_recorded: "#{PdfCjkHelpers::HIRAGANA}記録なし",
      no_refunds: "払い戻し：#{PdfCjkHelpers::KATAKANA}なし"
    }, age_disclosure: {
      heading: "年齢制限および身分証",
      badge: "%{age}歳以上 · 写真付き身分証明書が必要"
    } } }
  end

  def generate
    pdf_reader(described_class.new(order).generate)
  end

  it "renders runtime Japanese receipt lines and CJK event and item names with embedded Japanese fonts" do
    with_locales_enabled(%w[en ja])

    with_runtime_translations(:ja, ja_receipt) do
      reader = generate
      text = expect_clean_cjk_pdf(reader)

      expect(text).to include("HåfaPass 購入日本語チケット・領収書", "注文番号：#{order.reference}", "注文日：2026年10月1日 14:30 ChST",
        "イベント：#{PdfCjkHelpers::MIXED} · 2026年10月12日 18:00 ChST",
        "#{ticket_type.name} × 2（単価 #{UsdMoney.format_cents(2500)}）：#{UsdMoney.format_cents(5000)}",
        "お支払い合計：#{UsdMoney.format_cents(order.total_cents)}", "ひらがな記録なし", "払い戻し：カタカナなし",
        "年齢制限および身分証", "21歳以上 · 写真付き身分証明書が必要")
      expect(text).not_to include("Order number", "Total paid", order.buyer_name)
      expect(embedded_font_names(reader)).to include(a_string_matching(/NotoSansJP/))
    end
  end

  it "wraps long Japanese event and item names inside the page without dropping text" do
    with_locales_enabled(%w[en ja])
    event.update!(title: "#{PdfCjkHelpers::MIXED} #{PdfCjkHelpers::LONG_CJK}")
    long_item = create(:order_item, order: order, ticket_type: ticket_type, name: "#{PdfCjkHelpers::KANJI} #{PdfCjkHelpers::LONG_CJK}")

    with_runtime_translations(:ja, ja_receipt) do
      reader = generate
      text = expect_clean_cjk_pdf(reader)
      expect(squish_cjk(text)).to include(squish_cjk(event.title), squish_cjk(long_item.name), "注文番号：#{order.reference}")
    end
  end

  it "renders English for a persisted Japanese order while Japanese is disabled" do
    with_runtime_translations(:ja, ja_receipt) do
      text = expect_clean_cjk_pdf(generate)
      expect(text).to include("HåfaPass purchase receipt", "Order number: #{order.reference}",
        "Total paid: #{UsdMoney.format_cents(order.total_cents)}", "Payment method: Not recorded", PdfCjkHelpers::MIXED, ticket_type.name)
      expect(text).not_to include("注文番号", "お支払い合計")
    end
  end

  it "falls back to English line by line for missing, blank, Unicode-whitespace and placeholder-mismatched strings" do
    with_locales_enabled(%w[en ja])
    # Drop the committed Japanese receipt copy so every other key is missing.
    I18n.backend.eager_load!
    I18n.backend.translations[:ja]&.dig(:emails)&.delete(:receipt)

    with_runtime_translations(:ja, emails: { receipt: {
      title: "　",
      order_number: "注文番号：%{order}",
      total_paid: "   ",
      subtotal: "小計：%{amount}"
    } }) do
      text = expect_clean_cjk_pdf(generate)
      expect(text).to include("HåfaPass purchase receipt", "Order number: #{order.reference}",
        "Total paid: #{UsdMoney.format_cents(order.total_cents)}", "小計：#{UsdMoney.format_cents(order.subtotal_cents)}",
        "Service fee: #{UsdMoney.format_cents(order.service_fee_cents)}", "Refunds: none")
    end
  ensure
    I18n.reload!
  end
end

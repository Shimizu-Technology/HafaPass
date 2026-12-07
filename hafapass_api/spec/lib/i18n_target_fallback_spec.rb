require "rails_helper"

RSpec.describe I18nTargetFallback do
  describe ".translate" do
    let(:key) { "ticket_documents.pdf.seller_line" }
    let(:english) { "Sold by Seller · Tickets by HåfaPass" }

    def translate(locale = :ja)
      described_class.translate(key, locale: locale, seller: "Seller", service: "HåfaPass")
    end

    it "uses a compatible target string" do
      with_runtime_translations(:ja, ticket_documents: { pdf: { seller_line: "販売元：%{seller} · %{service}" } }) do
        expect(translate).to eq("販売元：Seller · HåfaPass")
      end
    end

    ["", "　", "  \t", "販売元：%{merchant}", "販売元：%{seller}", "%{scope} %{seller} %{service}"].each do |value|
      it "falls back to English for #{value.inspect}" do
        with_runtime_translations(:ja, ticket_documents: { pdf: { seller_line: value } }) do
          expect(translate).to eq(english)
        end
      end
    end

    it "falls back to English for a missing key and never returns a missing-translation marker" do
      expect(described_class.translate("ticket_documents.notice.invalid_title", locale: :ja))
        .to eq("This ticket is no longer valid")
      expect(translate(:en)).to eq(english)
    end

    it "uses English when locale is nil or blank, even if I18n.locale is :ja" do
      with_runtime_translations(:ja, ticket_documents: { pdf: { seller_line: "販売元：%{seller} · %{service}" } }) do
        I18n.with_locale(:ja) do
          expect(described_class.translate(key, locale: nil, seller: "Seller", service: "HåfaPass")).to eq(english)
          expect(described_class.translate(key, locale: "", seller: "Seller", service: "HåfaPass")).to eq(english)
        end
      end
    end

    it "does not raise on non-String YAML keys or missing English keys, and honors %% escaped percents" do
      expect(described_class.translate("ticket_documents.pdf", locale: :ja, seller: "Seller")).to be_a(Hash)
      expect(described_class.translate("ticket_documents.does_not_exist", locale: :ja))
        .to include("Translation missing")

      with_runtime_translations(:en, test_escape: "Save 100%% with %{name}") do
        with_runtime_translations(:ja, test_escape: "%{name}で100%%お得") do
          expect(described_class.translate("test_escape", locale: :ja, name: "HåfaPass"))
            .to eq("HåfaPassで100%お得")
        end
      end
    end
  end
end

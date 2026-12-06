# frozen_string_literal: true

require "rails_helper"

RSpec.describe Translatable do
  let(:event) do
    create(:event, :published, title: "Sunset Fiesta", short_description: "Music by the bay", description: "")
  end

  def translation_entry(text, locales_map)
    locales_map.merge(Translatable::DIGEST_KEY => Translatable.digest(text))
  end

  describe "#translation_complete?" do
    it "evaluates completeness against default targets when locales is omitted and against explicit locales when passed" do
      with_locales_enabled(%w[en ja ko], machine_translation: true)
      event.update_columns(translations: {
        "title" => translation_entry(event.title, "ja" => "[ja] Sunset Fiesta"),
        "short_description" => translation_entry(event.short_description, "ja" => "[ja] Music by the bay")
      })

      expect(event.translation_complete?).to be(false)
      expect(event.translation_complete?(locales: ["ja"])).to be(true)
      expect(event.translation_complete?(locales: :ja)).to be(true)
      expect(event.translation_complete?(locales: %w[ja ko])).to be(false)
      expect(event.translation_complete?(locales: [])).to be(false)
    end

    it "returns false when the English source digest no longer matches" do
      with_locales_enabled(%w[en ja], machine_translation: true)
      event.update_columns(translations: {
        "title" => translation_entry("Old Title", "ja" => "[ja] Old Title"),
        "short_description" => translation_entry(event.short_description, "ja" => "[ja] Music by the bay")
      })

      expect(event.translation_complete?(locales: ["ja"])).to be(false)
    end
  end

  describe "#translation_resolved?" do
    it "treats blank, current, and currently-withheld fields as resolved for the specified locales" do
      with_locales_enabled(%w[en ja ko], machine_translation: true)
      event.update_columns(
        description: "Call (671) 555-0100",
        translations: {
          "title" => translation_entry(event.title, "ja" => "[ja] Sunset Fiesta"),
          "short_description" => translation_entry(event.short_description, "ja" => "[ja] Music by the bay"),
          "description" => {
            Translatable::DIGEST_KEY => Translatable.digest("Call (671) 555-0100"),
            Translatable::WITHHELD_KEY => true
          }
        }
      )

      expect(event.translation_complete?(locales: ["ja"])).to be(false)
      expect(event.translation_resolved?(locales: ["ja"])).to be(true)
      expect(event.translation_resolved?(locales: %w[ja ko])).to be(false)
      expect(event.translation_resolved?).to be(false)
    end
  end
end

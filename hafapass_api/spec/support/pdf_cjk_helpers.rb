require "pdf/reader"

# Japanese buyer document checks shared by the ticket, receipt and attachment
# notice PDF specs. Target strings live only in memory for the example, so no
# committed target catalog is needed.
module PdfCjkHelpers
  HIRAGANA = "ひらがな".freeze
  KATAKANA = "カタカナ".freeze
  KANJI = "日本語チケット・領収書".freeze
  MIXED = "Copa de Marianas 2027 日本語VIPパス".freeze
  LONG_CJK = ("日本語の長いイベント名とVIPパス・" * 12).freeze

  def with_runtime_translations(locale, translations)
    I18n.backend.eager_load!
    I18n.backend.store_translations(locale, translations)
    yield
  ensure
    I18n.reload!
  end

  def pdf_reader(bytes)
    PDF::Reader.new(StringIO.new(bytes))
  end

  # Layout text plus the raw text runs: PDF::Reader's layout grid can drop a
  # small line drawn just above a different-size line, even though it renders.
  def pdf_full_text(reader)
    reader.pages.flat_map { |page| [page.text(skip_overlapping: false), *page.runs.map(&:text)] }.join("\n")
  end

  def embedded_font_names(reader)
    reader.pages.flat_map do |page|
      page.fonts.values.map { |font| reader.objects.deref(font)[:BaseFont].to_s }
    end.uniq
  end

  # Every drawn character lands inside the page, so nothing is clipped off the
  # edge, and no replacement glyph or missing-translation marker is printed.
  def expect_clean_cjk_pdf(reader)
    text = pdf_full_text(reader)
    expect(text.strip).not_to be_empty
    expect(text).not_to include("?", "�", "translation missing", "Translation missing")
    reader.pages.each do |page|
      _, _, width, height = page.attributes[:MediaBox]
      page.runs(merge: false).each do |run|
        expect(run.x).to be >= 0
        expect(run.endx).to be <= width + 0.5
        expect(run.y).to be_between(0, height)
      end
    end
    text
  end

  def squish_cjk(text)
    text.gsub(/[[:space:]]+/, "")
  end
end

RSpec.configure do |config|
  config.include PdfCjkHelpers
end

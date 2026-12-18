module Radbas::Mail::MIME
  # Converts text in a named charset to UTF-8, leniently.
  #
  # Charset names go through an alias table for common mislabelings (`latin1`,
  # `ks_c_5601-1987`, `gb2312`, …). ISO-8859-1 and US-ASCII are decoded as
  # Windows-1252, like browsers do. Undecodable bytes are dropped or replaced and a
  # warning is added; unknown charsets are read as UTF-8 with a Windows-1252 fallback.
  module Charset
    extend self

    # Charsets read as UTF-8 (with a Windows-1252 fallback for 8-bit data, except for
    # declared UTF-8, where invalid bytes are replaced).
    UTF8 = {
      "", "utf-8", "utf8", "us-ascii", "ascii", "ansi_x3.4-1968", "x-unknown", "unknown-8bit",
      "unknown", "8bit", "default",
    }

    # Charsets decoded as Windows-1252, a superset of the printable ISO-8859-1 range.
    LATIN1 = {
      "iso-8859-1", "iso8859-1", "iso_8859-1", "latin1", "latin-1", "l1", "cp819", "windows-1252",
      "cp1252", "x-cp1252",
    }

    # Mislabeled or legacy names mapped to the iconv name of a compatible charset.
    ALIASES = {
      "utf-7"             => "UTF-7",
      "unicode-1-1-utf-7" => "UTF-7",
      "ks_c_5601-1987"    => "CP949",
      "ks_c_5601-1989"    => "CP949",
      "ks_c_5601"         => "CP949",
      "ksc5601"           => "CP949",
      "euc-kr"            => "CP949",
      "gb2312"            => "GB18030",
      "gb_2312-80"        => "GB18030",
      "gbk"               => "GB18030",
      "x-gbk"             => "GB18030",
      "cp936"             => "GB18030",
      "big5"              => "BIG5-HKSCS",
      "x-x-big5"          => "BIG5-HKSCS",
      "shift_jis"         => "CP932",
      "shift-jis"         => "CP932",
      "sjis"              => "CP932",
      "x-sjis"            => "CP932",
      "windows-31j"       => "CP932",
      "iso-8859-8-i"      => "ISO-8859-8",
      "iso-8859-8-e"      => "ISO-8859-8",
      "iso-8859-6-i"      => "ISO-8859-6",
      "iso-8859-6-e"      => "ISO-8859-6",
      "windows-874"       => "CP874",
      "tis-620"           => "CP874",
      "iso-8859-11"       => "CP874",
      "macintosh"         => "MACINTOSH",
      "x-mac-roman"       => "MACINTOSH",
    }

    # Decodes *bytes* in *charset* to a valid UTF-8 string. Never raises.
    def decode(
      bytes : Bytes,
      charset : String?,
      warnings : Array(String)? = nil,
    ) : String
      name = normalize(charset)
      if UTF8.includes?(name)
        return utf8(
          bytes,
          name,
          warnings,
        )
      end
      return latin1(bytes) if LATIN1.includes?(name)
      name = ALIASES[name]? || name.sub(/\A(?:x-)?cp-?(\d+)\z/, "CP\\1")
      convert(
        bytes,
        name,
        charset,
        warnings,
      )
    end

    # Decodes *bytes* as Windows-1252, falling back to ISO-8859-1 (which maps every byte).
    def latin1(bytes : Bytes) : String
      String.new(bytes, "WINDOWS-1252")
    rescue ArgumentError
      String.new(bytes, "ISO-8859-1")
    end

    private def utf8(
      bytes : Bytes,
      name : String,
      warnings : Array(String)?,
    ) : String
      string = String.new(bytes)
      return string if string.valid_encoding?
      if name.starts_with?("utf")
        warnings.try &.<< "invalid UTF-8 data replaced"
        string.scrub
      else
        warnings.try &.<< "8-bit data in #{name.empty? ? "unlabeled" : name} text read as Windows-1252"
        latin1(bytes)
      end
    end

    private def convert(
      bytes : Bytes,
      name : String,
      label : String?,
      warnings : Array(String)?,
    ) : String
      String.new(bytes, name)
    rescue error : ArgumentError
      if error.message.to_s.starts_with?("Invalid encoding")
        warnings.try &.<< "unknown charset #{label.inspect}"
        return utf8(
          bytes,
          "unknown",
          warnings,
        )
      end
      warnings.try &.<< "invalid #{label} data skipped"
      begin
        String.new(
          bytes,
          name,
          invalid: :skip,
        )
      rescue ArgumentError
        utf8(
          bytes,
          "unknown",
          nil,
        )
      end
    end

    private def normalize(charset : String?) : String
      charset.to_s.strip.strip('"').downcase
    end
  end
end

using System.Text;
using System.Text.RegularExpressions;

record TranscriptTurn(string Role, string Text);
record TranscriptRequest(TranscriptTurn[]? Messages);

static class TranscriptPdf
{
    static string Escape(string s) =>
        s.Replace("\\", "\\\\").Replace("(", "\\(").Replace(")", "\\)");

    public static byte[] Render(TranscriptTurn[] messages)
    {
        var lines = new List<string>();

        foreach (var turn in messages)
        {
            lines.Add(turn.Role == "user" ? "Visitor:" : "ILA:");

            foreach (var paragraph in turn.Text.Replace("\r", "").Split('\n'))
            {
                var text = Regex.Replace(paragraph, @"[\x00-\x1f]", " ")
                    .Replace("—", "-").Replace("–", "-")
                    .Replace("’", "'").Replace("“", "\"").Replace("”", "\"");

                while (text.Length > 85)
                {
                    int cut = text.LastIndexOf(' ', 85);
                    if (cut < 1) cut = 85;
                    lines.Add(text[..cut]);
                    text = text[cut..].TrimStart();
                }

                lines.Add(text);
            }

            lines.Add("");
        }

        var objects = new List<string>
        {
            "<< /Type /Catalog /Pages 2 0 R >>",
            "",
            "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>"
        };

        var pages = new List<int>();
        var chunks = lines.Chunk(45).ToArray();

        for (int i = 0; i < chunks.Length; i++)
        {
            int page = objects.Count + 1;
            pages.Add(page);

            var content = new StringBuilder();

            content.AppendLine("BT /F1 17 Tf 50 750 Td (ILA - Engagement Snapshot) Tj ET");
            content.AppendLine($"BT /F1 9 Tf 50 730 Td ({DateTime.UtcNow:yyyy-MM-dd HH:mm} UTC) Tj ET");
            content.AppendLine("BT /F1 10 Tf 50 700 Td 14 TL");

            foreach (var line in chunks[i])
                content.AppendLine($"({Escape(line)}) Tj T*");

            content.AppendLine("ET");
            content.AppendLine($"BT /F1 9 Tf 50 35 Td (Page {i + 1} of {chunks.Length}) Tj ET");

            string stream = content.ToString();

            objects.Add($"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents {page + 1} 0 R >>");
            objects.Add($"<< /Length {Encoding.Latin1.GetByteCount(stream)} >>\nstream\n{stream}endstream");
        }

        objects[1] = $"<< /Type /Pages /Count {pages.Count} /Kids [{string.Join(" ", pages.Select(x => $"{x} 0 R"))}] >>";

        using var output = new MemoryStream();

        void Write(string text) => output.Write(Encoding.Latin1.GetBytes(text));

        Write("%PDF-1.4\n");
        var offsets = new List<long> { 0 };

        for (int i = 0; i < objects.Count; i++)
        {
            offsets.Add(output.Position);
            Write($"{i + 1} 0 obj\n{objects[i]}\nendobj\n");
        }

        long xref = output.Position;

        Write($"xref\n0 {offsets.Count}\n0000000000 65535 f \n");

        foreach (long offset in offsets.Skip(1))
            Write($"{offset:0000000000} 00000 n \n");

        Write($"trailer\n<< /Size {offsets.Count} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n");

        return output.ToArray();
    }
}

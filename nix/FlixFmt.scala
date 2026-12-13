/*
 * Copyright 2026 Flix Authors
 *
 * Use of this source code is governed by the Apache 2.0 license
 * that can be found in the LICENSE.md file.
 */
import ca.uwaterloo.flix.api.Flix
import ca.uwaterloo.flix.api.lsp.{FormatterLsp, TextEdit}
import ca.uwaterloo.flix.language.ast.shared.{Origin, SecurityContext, Source, SourceName}
import ca.uwaterloo.flix.language.ast.{ChangeSet, ReadAst, SyntaxTree}
import ca.uwaterloo.flix.language.phase.{Lexer, Parser2}

import java.nio.charset.StandardCharsets
import java.nio.file.{Files, Path, Paths}

/**
  * Formats the given Flix source files using the compiler's pretty-printer.
  *
  * Unlike `flix format FILE`, this never type-checks: it only lexes and parses,
  * so a file that references definitions from elsewhere (or that does not
  * compile) can still be formatted. This is what the language server does.
  *
  * Used as the `*.flix` formatter for treefmt; see flake.nix.
  */
object FlixFmt {
  def main(args: Array[String]): Unit = {
    val paths: List[Path] = args.toList.map(a => Paths.get(a).toAbsolutePath.normalize())
    if (paths.isEmpty) return

    val flix = new Flix()
    // Keep the lexer/parser sequential so they do not need the compiler thread
    // pool, which is only created by a full Flix.check().
    flix.options = flix.options.copy(threads = 1)

    val sctx = SecurityContext.Unrestricted
    val sources = paths.map { p =>
      val text = new String(Files.readAllBytes(p), StandardCharsets.UTF_8)
      Source.fromString(SourceName.PathName(p), Origin.User, sctx, text)
    }

    val readRoot = ReadAst.Root(sources.map(src => src -> ()).toMap)
    val (tokens, _) = Lexer.run(readRoot, Map.empty, ChangeSet.Everything)(flix)
    val (syntaxTree, _) = Parser2.run(tokens, SyntaxTree.empty, ChangeSet.Everything)(flix)

    // Format each file on its own so that one file the pretty-printer cannot
    // handle (e.g. a very deeply nested expression) does not abort the batch.
    // Only write when the formatted text actually differs, so that treefmt's
    // change detection does not see every file as modified.
    paths.zip(sources).foreach {
      case (path, source) =>
        try {
          val original = new String(source.data)
          val edits = FormatterLsp.format(syntaxTree, source.sourceName)
          if (edits.nonEmpty) {
            val updated = applyTextEdits(original, edits)
            if (updated != original) {
              Files.write(path, updated.getBytes(StandardCharsets.UTF_8))
            }
          }
        } catch {
          case ex: Throwable =>
            System.err.println(s"flix-fmt: skipped '$path': ${ex.getClass.getSimpleName}: ${ex.getMessage}")
        }
    }
  }

  /**
    * Applies the given text edits to `src`.
    *
    * This mirrors the (private) implementation in `FormatterLsp`.
    */
  private def applyTextEdits(src: String, edits: List[TextEdit]): String = {
    val sortedEdits = edits.sortBy(e => (e.range.start.line, e.range.start.character)).reverse
    val sb = new StringBuilder(src)
    val lineOffsets = computeLineOffsets(src)

    for (edit <- sortedEdits) {
      val start =
        lineOffsets(edit.range.start.line - 1) + (edit.range.start.character - 1)

      val endLineIdx = math.min(edit.range.end.line - 1, lineOffsets.length - 1)
      val end = math.min(
        lineOffsets(endLineIdx) + (edit.range.end.character - 1),
        sb.length()
      )

      sb.replace(start, end, edit.newText)
    }

    sb.toString()
  }

  /**
    * Computes the starting offsets of each line in the given string.
    */
  private def computeLineOffsets(src: String): Array[Int] = {
    val lines = src.split("\n", -1)
    val offsets = new Array[Int](lines.length + 1)
    var currentOffset = 0
    for (i <- lines.indices) {
      offsets(i) = currentOffset
      currentOffset += lines(i).length + 1
    }
    offsets(lines.length) = currentOffset
    offsets
  }
}

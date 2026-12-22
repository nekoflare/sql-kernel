#include "sqlos/positions.hpp"

#include "sql_parser/lexer.hpp"

namespace sqlos {

std::vector<SourcePos> statement_positions(std::string_view input) {
  std::vector<SourcePos> out;
  sql::Lexer lexer(input);

  bool in_statement = false;
  SourcePos start;
  // CREATE TRIGGER ... BEGIN a; b; END is one statement: its own semicolons
  // do not end it. `words` counts tokens up to TRIGGER, `depth` the open
  // BEGIN and CASE blocks after it.
  std::size_t words = 0;
  bool create = false;
  bool trigger = false;
  int depth = 0;
  for (;;) {
    const sql::Token token = lexer.next();
    if (token.kind == sql::TokenKind::End) break;
    if (!in_statement) {
      words = 0;
      trigger = false;
      depth = 0;
    }
    ++words;
    if (words == 2 && create && token.kind == sql::TokenKind::Identifier &&
        sql::to_upper_ascii(token.text) == "TRIGGER") {
      trigger = true;
    }
    if (words == 1) create = token.kind == sql::TokenKind::KeywordCreate;
    if (trigger) {
      if (token.kind == sql::TokenKind::KeywordBegin ||
          token.kind == sql::TokenKind::KeywordCase) {
        ++depth;
      } else if (token.kind == sql::TokenKind::KeywordEnd && depth > 0) {
        --depth;
      }
      if (depth > 0) continue;
    }
    if (token.kind == sql::TokenKind::Semicolon) {
      if (in_statement) {
        out.push_back(start);
        in_statement = false;
      }
      continue;
    }
    if (!in_statement) {
      start.line = token.line;
      start.column = token.column;
      in_statement = true;
    }
  }
  if (in_statement) out.push_back(start);
  return out;
}

}  // namespace sqlos

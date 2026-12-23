// sqlos — SQL validator / ahead-of-time compiler for the SQL-OS project.
//
//   sqlos [FILE]                  validate FILE (or stdin); exit 1 on errors
//   sqlos --check [FILE]          same (validation is the default mode)
//   sqlos --emit OUT.cpp [FILE]   validate, then compile to C++ at OUT.cpp
//   sqlos --help                  usage
//
// Every issue is printed as "error: line L:C: message" — the same shape the
// parser uses for syntax errors, so tooling can consume either uniformly.
// A construct the compiler cannot emit yet is reported the same way with
// "not yet compiled: ...": the CLI never writes a partial translation unit.

#include <algorithm>
#include <fstream>
#include <iostream>
#include <sstream>
#include <string>
#include <vector>

#include "sql_parser/error.hpp"
#include "sql_parser/parser.hpp"
#include "sqlos/codegen.hpp"
#include "sqlos/validate.hpp"

namespace {

void usage(std::ostream& out) {
  out << "usage: sqlos [--check] [--emit OUT.cpp] [FILE...]\n"
         "\n"
         "Validates a SQL program for the SQL-OS built-in tables:\n"
         "  io_8/16/32_read (SELECT-only; WHERE port = <expr>, plus an\n"
         "  optional wait = <ms> budget that re-reads until the WHERE holds),\n"
         "  io_8/16/32_write (INSERT-only),\n"
         "  memory, volatile_memory (byte-addressed, address-constrained)\n"
         "\n"
         "--check is the default mode: report issues and exit.\n"
         "--emit writes the validated program as one C++ translation unit\n"
         "(compiled later with g++ -ffreestanding; no interpreter involved).\n"
         "\n"
         "Several FILEs are one program. Reads stdin when there is none. Exit status: 0 = valid,\n"
         "1 = validation/compile errors, 2 = usage/IO errors.\n";
}

}  // namespace

int main(int argc, char** argv) {
  std::vector<std::string> paths;
  std::string emit_path;
  for (int i = 1; i < argc; ++i) {
    const std::string arg = argv[i];
    if (arg == "-h" || arg == "--help") {
      usage(std::cout);
      return 0;
    }
    if (arg == "--check") {
      // Validation-only mode; it is also the default when --emit is absent.
      continue;
    }
    if (arg == "--emit") {
      if (i + 1 >= argc) {
        std::cerr << "error: --emit requires an output file\n";
        usage(std::cerr);
        return 2;
      }
      emit_path = argv[++i];
      continue;
    }
    paths.push_back(arg);
  }

  std::string input;
  std::vector<std::size_t> first_lines;  // of each file within `input`
  std::size_t lines = 0;
  if (paths.empty()) paths.push_back("-");
  for (const std::string& path : paths) {
    std::ostringstream buffer;
    if (path == "-") {
      buffer << std::cin.rdbuf();
    } else {
      std::ifstream file(path, std::ios::binary);
      if (!file) {
        std::cerr << "error: cannot open " << path << "\n";
        return 2;
      }
      buffer << file.rdbuf();
    }
    std::string text = buffer.str();
    if (paths.size() > 1 && !text.empty() && text.back() != '\n') text += '\n';
    first_lines.push_back(lines);
    lines += static_cast<std::size_t>(std::count(text.begin(), text.end(), '\n'));
    input += text;
  }
  // "error: line L:C: ...", with the file's name when there are several.
  const auto report = [&](sqlos::SourcePos pos, const std::string& message) {
    std::size_t k = paths.size() - 1;
    while (k > 0 && pos.line <= first_lines[k]) --k;
    pos.line -= first_lines[k];
    std::cerr << "error: " << (paths.size() > 1 ? paths[k] + ": " : "")
              << sqlos::format_issue({pos, message}) << "\n";
  };

  if (emit_path.empty()) {
    const sqlos::ValidationResult result = sqlos::validate_source(input);
    for (const sqlos::Issue& issue : result.issues) {
      report(issue.pos, issue.message);
    }
    if (!result.ok()) {
      std::cerr << result.issues.size() << " error(s)\n";
      return 1;
    }
    return 0;
  }

  // --emit: parse once, validate, then compile to C++.
  std::vector<sql::Statement> statements;
  try {
    statements = sql::Parser(input).parse_all();
  } catch (const sql::ParseError& error) {
    // what() starts with "line L:C: ", which report() says itself.
    const std::string what = error.what();
    const std::size_t split = what.find(": ");
    report({error.line(), error.column()},
           split == std::string::npos ? what : what.substr(split + 2));
    std::cerr << "1 error(s)\n";
    return 1;
  }
  const std::vector<sqlos::SourcePos> positions =
      sqlos::statement_positions(input);

  const sqlos::ValidationResult validated = sqlos::validate(statements, positions);
  for (const sqlos::Issue& issue : validated.issues) {
    report(issue.pos, issue.message);
  }
  if (!validated.ok()) {
    std::cerr << validated.issues.size() << " error(s)\n";
    return 1;
  }

  const sqlos::CodegenResult generated = sqlos::generate(statements, positions);
  for (const sqlos::CodegenError& error : generated.errors) {
    report(error.pos, error.message);
  }
  if (!generated.ok()) {
    std::cerr << generated.errors.size() << " error(s)\n";
    return 1;
  }

  std::ofstream out(emit_path, std::ios::binary);
  if (!out) {
    std::cerr << "error: cannot write " << emit_path << "\n";
    return 2;
  }
  out << generated.code;
  if (!out) {
    std::cerr << "error: cannot write " << emit_path << "\n";
    return 2;
  }
  return 0;
}

// SPDX-License-Identifier: MIT OR Apache-2.0
// Parse captured type signatures, never execute transcript code.
const ts = require('typescript');
const fs = require('node:fs');
const input = JSON.parse(fs.readFileSync(0, 'utf8'));
const output = {};
for (const tool of input) {
  const signature = tool.signature;
  const start = signature.indexOf('(');
  const end = signature.lastIndexOf('):');
  const value = signature.slice(start + 1, end).trim();
  if (!value) { output[tool.path] = []; continue; }
  const type = ts.createSourceFile('signature.ts', 'type Input = ' + value + ';', ts.ScriptTarget.Latest, true, ts.ScriptKind.TS);
  const declaration = type.statements[0];
  if (!type.parseDiagnostics.length && ts.isTypeAliasDeclaration(declaration) && ts.isTypeLiteralNode(declaration.type)) {
    output[tool.path] = declaration.type.members.filter(member => member.name && ts.isPropertySignature(member)).map(member => member.name.text);
  } else {
    const fn = ts.createSourceFile('signature.ts', 'declare function call(' + value + '): unknown;', ts.ScriptTarget.Latest, true, ts.ScriptKind.TS);
    if (fn.parseDiagnostics.length) throw Error('Unparseable signature for ' + tool.path);
    output[tool.path] = fn.statements[0].parameters.map(parameter => parameter.name.text);
  }
}
console.log(JSON.stringify(output));

import { HighlightStyle, syntaxHighlighting } from '@codemirror/language';
import { tags as t } from '@lezer/highlight';

export const code = syntaxHighlighting(
  HighlightStyle.define([
    { tag: [t.keyword, t.modifier, t.self, t.tagName], class: 'cm-code-keyword' },
    { tag: [t.string, t.special(t.string), t.character, t.attributeValue, t.inserted], class: 'cm-code-string' },
    { tag: [t.number, t.bool, t.null, t.atom, t.regexp, t.escape, t.attributeName, t.unit], class: 'cm-code-number' },
    { tag: [t.function(t.variableName), t.function(t.propertyName), t.definition(t.variableName), t.labelName, t.macroName], class: 'cm-code-function' },
    { tag: [t.typeName, t.className, t.namespace, t.propertyName], class: 'cm-code-type' },
    { tag: [t.comment, t.meta, t.operator, t.punctuation], class: 'cm-code-comment' },
    { tag: [t.invalid, t.deleted], class: 'cm-code-invalid' },
    { tag: t.variableName, class: 'cm-code-name' },
  ]),
);

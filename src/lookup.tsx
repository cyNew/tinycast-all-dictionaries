import {
  Action,
  ActionPanel,
  Color,
  Icon,
  LaunchProps,
  List,
  environment,
  getSelectedText,
  showToast,
  Toast,
} from "@raycast/api";
import { ChildProcess, execFile } from "child_process";
import { chmodSync } from "fs";
import { join } from "path";
import { useEffect, useRef, useState } from "react";

type Entry = { headword: string; summary: string; markdown: string; text: string };
type DictResult = { dictionary: string; entries: Entry[] };

const helper = join(environment.assetsPath, "dict-lookup");
const tints = [Color.Blue, Color.Orange, Color.Green, Color.Purple, Color.Red, Color.Magenta, Color.Yellow];

// Recent lookups, so editing back to an earlier word is instant.
const cache = new Map<string, DictResult[]>();
function remember(word: string, r: DictResult[]) {
  cache.delete(word);
  cache.set(word, r);
  if (cache.size > 50) cache.delete(cache.keys().next().value as string);
}

function runHelper(word: string): Promise<DictResult[]> {
  return new Promise((resolve, reject) => {
    const call = (retry: boolean) =>
      execFile(helper, ["--limit", "5", word], { maxBuffer: 32 * 1024 * 1024 }, (error, stdout) => {
        if (error) {
          // Copied assets can lose the executable bit: restore it once and retry.
          if (retry && /EACCES|permission/i.test(String(error.message))) {
            try {
              chmodSync(helper, 0o755);
              return call(false);
            } catch {
              /* fall through */
            }
          }
          return reject(error);
        }
        try {
          resolve(JSON.parse(String(stdout)) as DictResult[]);
        } catch (e) {
          reject(e);
        }
      });
    call(true);
  });
}

// MARK: pronunciation

let speaking: ChildProcess | undefined;

const hasCJK = (s: string) => /[\u3400-\u9fff]/.test(s);

/** "幸运  xìngyùn" → "幸运" (headwords of Chinese dictionaries carry their pinyin). */
const speakable = (headword: string) => headword.split(/\s{2,}/)[0].trim();

function speak(text: string, language: "en-US" | "en-GB" | "zh-CN") {
  try {
    speaking?.kill();
  } catch {
    /* already finished */
  }
  speaking = execFile(helper, ["--speak", language, text], (error) => {
    if (error && !error.killed && error.signal == null) {
      showToast({ style: Toast.Style.Failure, title: "Couldn't pronounce", message: String(error.message) });
    }
  });
}

function PronounceActions({ word }: { word: string }) {
  if (hasCJK(word)) {
    return (
      <Action
        title="Pronounce"
        icon={Icon.SpeakerOn}
        shortcut={{ modifiers: ["cmd"], key: "p" }}
        onAction={() => speak(word, "zh-CN")}
      />
    );
  }
  return (
    <>
      <Action
        title="Pronounce (American)"
        icon={Icon.SpeakerOn}
        shortcut={{ modifiers: ["cmd"], key: "p" }}
        onAction={() => speak(word, "en-US")}
      />
      <Action
        title="Pronounce (British)"
        icon={Icon.SpeakerOn}
        shortcut={{ modifiers: ["cmd", "shift"], key: "p" }}
        onAction={() => speak(word, "en-GB")}
      />
    </>
  );
}

/** A selection worth looking up: one short phrase, without surrounding quotes or punctuation. */
function cleanSelection(raw: string): string {
  const text = raw
    .replace(/\s+/g, " ")
    .trim()
    .replace(/^[\s"'“”‘’«»「」『』《》()（）[\]【】.,;:!?。，；：！？、]+|[\s"'“”‘’«»「」『』《》()（）[\]【】.,;:!?。，；：！？、]+$/g, "");
  return text.length > 0 && text.length <= 80 ? text : "";
}

export default function Command(props: LaunchProps<{ arguments: { word?: string } }>) {
  const initial = (props.arguments?.word || props.fallbackText || "").trim();
  const [query, setQuery] = useState(initial);
  const [results, setResults] = useState<DictResult[]>([]);
  const [isLoading, setIsLoading] = useState(false);
  // Opened without a word (e.g. from its hotkey): look up what's selected in the app in front.
  const [readingSelection, setReadingSelection] = useState(initial === "");
  const latest = useRef(0);
  const typed = useRef(false);
  // Tinycast doesn't show a programmatic `searchText`, so the selected word goes in the placeholder.
  const [fromSelection, setFromSelection] = useState("");

  useEffect(() => {
    if (!readingSelection) return;
    getSelectedText()
      .then((raw) => {
        const word = cleanSelection(raw);
        if (word && !typed.current) {
          setQuery(word);
          setFromSelection(word);
        }
      })
      .catch(() => {
        /* nothing selected, or no Accessibility access: just wait for typing */
      })
      .finally(() => setReadingSelection(false));
  }, []);

  useEffect(() => {
    const word = query.trim();
    const id = ++latest.current;
    if (!word) {
      setResults([]);
      setIsLoading(false);
      return;
    }
    const cached = cache.get(word);
    if (cached) {
      setResults(cached);
      setIsLoading(false);
      return;
    }
    setIsLoading(true);
    const timer = setTimeout(() => {
      runHelper(word)
        .then((r) => {
          remember(word, r);
          if (id === latest.current) setResults(r);
        })
        .catch((e) => {
          if (id !== latest.current) return;
          setResults([]);
          showToast({ style: Toast.Style.Failure, title: "Lookup failed", message: String(e?.message ?? e) });
        })
        .finally(() => {
          if (id === latest.current) setIsLoading(false);
        });
    }, 120);
    return () => clearTimeout(timer);
  }, [query]);

  const word = query.trim();

  return (
    <List
      isLoading={isLoading || readingSelection}
      isShowingDetail={results.length > 0}
      searchText={query}
      onSearchTextChange={(text) => {
        if (text !== query) typed.current = text !== "";
        setQuery(text);
      }}
      searchBarPlaceholder={fromSelection && query === fromSelection ? fromSelection : "Look up a word in all dictionaries…"}
      throttle
    >
      {word === "" && readingSelection ? (
        <List.EmptyView icon={Icon.Text} title="Reading selection…" />
      ) : word === "" ? (
        <List.EmptyView icon={Icon.Book} title="Type a word" description="Definitions from every enabled dictionary" />
      ) : !isLoading && results.length === 0 ? (
        <List.EmptyView
          icon={Icon.MagnifyingGlass}
          title={`No definitions for “${word}”`}
          actions={
            <ActionPanel>
              <Action.OpenInBrowser title="Open in Dictionary" url={`dict://${encodeURIComponent(word)}`} />
            </ActionPanel>
          }
        />
      ) : (
        results.map((dict, d) => (
          <List.Section key={dict.dictionary} title={dict.dictionary}>
            {dict.entries.map((entry, i) => (
              <List.Item
                key={`${dict.dictionary}-${i}`}
                icon={{ source: Icon.Book, tintColor: tints[d % tints.length] }}
                title={entry.headword || word}
                subtitle={entry.summary}
                detail={<List.Item.Detail markdown={entry.markdown} />}
                actions={
                  <ActionPanel>
                    <Action.CopyToClipboard title="Copy Definition" content={entry.text} />
                    <PronounceActions word={speakable(entry.headword) || word} />
                    <Action.Paste title="Paste Definition" content={entry.text} />
                    <Action.OpenInBrowser
                      title="Open in Dictionary"
                      icon={Icon.Book}
                      url={`dict://${encodeURIComponent(entry.headword.split(/\s{2,}/)[0] || word)}`}
                      shortcut={{ modifiers: ["cmd"], key: "o" }}
                    />
                    <Action.CopyToClipboard
                      title="Copy Word"
                      content={entry.headword || word}
                      shortcut={{ modifiers: ["cmd", "shift"], key: "c" }}
                    />
                  </ActionPanel>
                }
              />
            ))}
          </List.Section>
        ))
      )}
    </List>
  );
}

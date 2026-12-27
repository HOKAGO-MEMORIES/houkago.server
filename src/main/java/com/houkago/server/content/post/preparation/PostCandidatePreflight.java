package com.houkago.server.content.post.preparation;

import java.text.Normalizer;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Locale;
import java.util.Objects;
import java.util.Set;

import org.springframework.stereotype.Component;

import com.houkago.server.content.post.source.ParsedPostCandidate;

@Component
public class PostCandidatePreflight {

	private final PostCandidatePreparer preparer;

	public PostCandidatePreflight(PostCandidatePreparer preparer) {
		this.preparer = Objects.requireNonNull(preparer, "preparer is required");
	}

	public List<PreparedPostCandidate> prepareAll(List<ParsedPostCandidate> candidates) {
		Objects.requireNonNull(candidates, "candidates are required");
		if (candidates.isEmpty()) {
			throw new IllegalArgumentException("Empty post scan: no index.md candidates found");
		}

		List<PreparedPostCandidate> preparedCandidates = new ArrayList<>(candidates.size());
		Set<String> sourcePaths = new HashSet<>();
		Set<String> slugs = new HashSet<>();

		for (ParsedPostCandidate candidate : candidates) {
			PreparedPostCandidate preparedCandidate = preparer.prepare(candidate);
			requireUnique("sourcePath", preparedCandidate.sourcePath(), sourcePaths);
			requireUnique("slug", preparedCandidate.metadata().slug(), slugs);
			preparedCandidates.add(preparedCandidate);
		}

		return List.copyOf(preparedCandidates);
	}

	private static void requireUnique(String field, String value, Set<String> values) {
		String key = Normalizer.normalize(value, Normalizer.Form.NFC).toUpperCase(Locale.ROOT);
		if (!values.add(key)) {
			throw new IllegalArgumentException("Duplicate post candidate " + field + ": " + value);
		}
	}
}

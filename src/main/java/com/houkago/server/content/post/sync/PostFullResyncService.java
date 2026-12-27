package com.houkago.server.content.post.sync;

import java.nio.file.Path;
import java.time.Instant;
import java.util.HashSet;
import java.util.List;
import java.util.Objects;
import java.util.Set;

import org.springframework.transaction.support.TransactionOperations;

import com.houkago.server.content.post.preparation.PostCandidatePreflight;
import com.houkago.server.content.post.preparation.PreparedPostCandidate;
import com.houkago.server.content.post.readmodel.PostReadModelRetirementService;
import com.houkago.server.content.post.readmodel.PostReadModelUpsertConflictException;
import com.houkago.server.content.post.readmodel.PostReadModelUpsertResult;
import com.houkago.server.content.post.readmodel.PostReadModelUpsertService;
import com.houkago.server.content.post.readmodel.PostReadModelUpsertStatus;
import com.houkago.server.content.post.source.ParsedPostCandidate;
import com.houkago.server.content.post.source.PostSourceCandidateLoader;

public class PostFullResyncService {

	private final PostSourceCandidateLoader candidateLoader;
	private final PostCandidatePreflight candidatePreflight;
	private final PostReadModelUpsertService upsertService;
	private final PostReadModelRetirementService retirementService;
	private final TransactionOperations transactions;

	public PostFullResyncService(
			PostSourceCandidateLoader candidateLoader,
			PostCandidatePreflight candidatePreflight,
			PostReadModelUpsertService upsertService,
			PostReadModelRetirementService retirementService,
			TransactionOperations transactions) {
		this.candidateLoader = Objects.requireNonNull(candidateLoader, "candidateLoader is required");
		this.candidatePreflight = Objects.requireNonNull(candidatePreflight, "candidatePreflight is required");
		this.upsertService = Objects.requireNonNull(upsertService, "upsertService is required");
		this.retirementService = Objects.requireNonNull(retirementService, "retirementService is required");
		this.transactions = Objects.requireNonNull(transactions, "transactions is required");
	}

	public PostFullResyncResult resync(Path postsRoot, String commitHash, Instant syncedAt) {
		Objects.requireNonNull(postsRoot, "postsRoot is required");
		String requiredCommitHash = requireText("commitHash", commitHash);
		if (requiredCommitHash.codePointCount(0, requiredCommitHash.length()) > 64) {
			throw new IllegalArgumentException("commitHash must not exceed 64 characters");
		}
		Objects.requireNonNull(syncedAt, "syncedAt is required");

		List<ParsedPostCandidate> candidates = candidateLoader.load(postsRoot);
		List<PreparedPostCandidate> preparedCandidates = candidatePreflight.prepareAll(candidates);
		// Keep filesystem I/O out of the write transaction. Upserts and retirement commit together.
		return transactions.execute(status -> apply(preparedCandidates, requiredCommitHash, syncedAt));
	}

	private PostFullResyncResult apply(
			List<PreparedPostCandidate> preparedCandidates, String requiredCommitHash, Instant syncedAt) {
		Set<Long> updatedIds = new HashSet<>();
		int createdCount = 0;
		int updatedCount = 0;
		int touchedCount = 0;

		for (PreparedPostCandidate candidate : preparedCandidates) {
			PostReadModelUpsertResult result = upsertService.upsertPreparedCandidate(
					candidate,
					requiredCommitHash,
					syncedAt);
			// MySQL collations can also equate distinct Unicode strings that pass Java preflight.
			if (!updatedIds.add(result.post().getId())) {
				throw new PostReadModelUpsertConflictException(
						"Multiple source posts resolve to the same database row: " + candidate.sourcePath());
			}
			if (result.status() == PostReadModelUpsertStatus.CREATED) {
				createdCount++;
			} else if (result.status() == PostReadModelUpsertStatus.UPDATED) {
				updatedCount++;
			} else if (result.status() == PostReadModelUpsertStatus.TOUCHED) {
				touchedCount++;
			}
		}

		Set<String> currentSourcePaths = preparedCandidates.stream()
				.map(PreparedPostCandidate::sourcePath)
				.collect(java.util.stream.Collectors.toUnmodifiableSet());
		int deletedCount = retirementService.retireMissingSources(currentSourcePaths, requiredCommitHash, syncedAt);
		int totalUpsertedCount = createdCount + updatedCount + touchedCount;
		return new PostFullResyncResult(
				preparedCandidates.size(),
				createdCount,
				updatedCount,
				touchedCount,
				totalUpsertedCount,
				deletedCount,
				requiredCommitHash,
				syncedAt);
	}

	private static String requireText(String field, String value) {
		if (value == null || value.isBlank()) {
			throw new IllegalArgumentException(field + " is required");
		}
		return value;
	}
}

package com.houkago.server.content.post.sync;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.Instant;

import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.resttestclient.TestRestTemplate;
import org.springframework.boot.resttestclient.autoconfigure.AutoConfigureTestRestTemplate;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.testcontainers.service.connection.ServiceConnection;
import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.jdbc.core.JdbcTemplate;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;
import org.testcontainers.mysql.MySQLContainer;

import com.houkago.server.content.post.metadata.InvalidPostMetadataException;
import com.houkago.server.content.post.policy.PostSourceStatus;
import com.houkago.server.content.post.policy.PostSyncStatus;
import com.houkago.server.content.post.policy.PostVisibility;
import com.houkago.server.content.post.readmodel.PostReadModelRepository;
import com.houkago.server.content.post.readmodel.PostReadModelUpsertConflictException;
import com.houkago.server.content.post.source.InvalidPostSourceLayoutException;

@Testcontainers
@AutoConfigureTestRestTemplate
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT, properties = {
		"spring.jpa.hibernate.ddl-auto=validate",
		"spring.flyway.enabled=true",
		"houkago.resync.enabled=false",
		"houkago.assets.public-origin=https://assets.example.test"
})
class PostFullResyncServiceIntegrationTest {

	private static final Instant FIRST_SYNCED_AT = Instant.parse("2026-08-17T00:00:00Z");
	private static final Instant SECOND_SYNCED_AT = Instant.parse("2026-08-17T01:00:00Z");
	private static final Instant THIRD_SYNCED_AT = Instant.parse("2026-08-17T02:00:00Z");

	@Container
	@ServiceConnection
	static final MySQLContainer mysql = new MySQLContainer("mysql:8.4.0");

	@Autowired
	private PostFullResyncService resyncService;

	@Autowired
	private PostReadModelRepository repository;

	@Autowired
	private JdbcTemplate jdbc;

	@Autowired
	private TestRestTemplate restTemplate;

	@TempDir
	private Path postsRoot;

	@BeforeEach
	void setUp() {
		repository.deleteAll();
	}

	@Test
	void emptyScanPreservesTheLastValidRevisionUntilAnExplicitUnpublish() throws IOException {
		Path live = writePost("blog/live/index.md", "live", "Still public.");
		resyncService.resync(postsRoot, "initial", FIRST_SYNCED_AT);
		Files.delete(live);

		assertThatThrownBy(() -> resyncService.resync(postsRoot, "empty", SECOND_SYNCED_AT))
				.isInstanceOf(IllegalArgumentException.class)
				.hasMessageContaining("Empty post scan");
		assertThat(repository.findBySlug("live").orElseThrow().getCommitHash()).isEqualTo("initial");

		Files.writeString(live, markdown("live", "Now private.").replace("status: published", "status: draft"));
		resyncService.resync(postsRoot, "unpublished", THIRD_SYNCED_AT);
		assertThat(restTemplate.getForEntity("/api/posts/live", String.class).getStatusCode())
				.isEqualTo(HttpStatus.NOT_FOUND);
	}

	@Test
	void schemaViolationInLastCandidateIsRejectedBeforeAnyWrite() throws IOException {
		writePost("blog/a-valid/index.md", "a-valid", "First.");
		Path last = writePost("blog/z-long/index.md", "z-long", "Last.");
		Files.writeString(last, markdown("z-long", "Last.").replace("Post z-long", "x".repeat(256)));

		assertThatThrownBy(() -> resyncService.resync(postsRoot, "bad-metadata", FIRST_SYNCED_AT))
				.isInstanceOf(InvalidPostMetadataException.class)
				.hasMessageContaining("title");
		assertThat(repository.count()).isZero();
	}

	@Test
	void databaseCollationCollisionRollsBackEarlierWritesAndAllowsRetry() throws IOException {
		writePost("blog/a-first/index.md", "a-first", "Before.");
		resyncService.resync(postsRoot, "initial", FIRST_SYNCED_AT);
		writePost("blog/a-first/index.md", "a-first", "After.");
		writePost("blog/cafe/index.md", "cafe", "First spelling.");
		Path conflicting = writePost("blog/café/index.md", "café", "Second spelling.");

		assertThatThrownBy(() -> resyncService.resync(postsRoot, "collision", SECOND_SYNCED_AT))
				.isInstanceOf(PostReadModelUpsertConflictException.class)
				.hasMessageContaining("same database row");
		assertThat(repository.count()).isOne();
		assertThat(repository.findBySlug("a-first").orElseThrow().getRawBody()).isEqualTo("Before.");

		Files.delete(conflicting);
		PostFullResyncResult retry = resyncService.resync(postsRoot, "fixed", THIRD_SYNCED_AT);
		assertThat(retry.createdCount()).isOne();
		assertThat(retry.updatedCount()).isOne();
		assertThat(repository.findBySlug("a-first").orElseThrow().getRawBody()).isEqualTo("After.");
	}

	@Test
	void databaseFailureDuringRetirementRollsBackUpdatesAndInsertsAndRetryConverges() throws IOException {
		Path retired = writePost("blog/retired/index.md", "retired", "Old public post.");
		writePost("blog/changed/index.md", "changed", "Before.");
		resyncService.resync(postsRoot, "initial", FIRST_SYNCED_AT);
		Files.delete(retired);
		writePost("blog/changed/index.md", "changed", "After.");
		writePost("blog/added/index.md", "added", "New.");

		// A real MySQL constraint failure occurs at flush after all upserts were executed.
		jdbc.execute("ALTER TABLE post_read_models ADD CONSTRAINT test_retirement CHECK (sync_status <> 'deleted')");
		try {
			assertThatThrownBy(() -> resyncService.resync(postsRoot, "retry", SECOND_SYNCED_AT))
					.hasStackTraceContaining("test_retirement");
		} finally {
			jdbc.execute("ALTER TABLE post_read_models DROP CHECK test_retirement");
		}

		assertThat(repository.findBySlug("added")).isEmpty();
		assertThat(repository.findBySlug("changed").orElseThrow().getRawBody()).isEqualTo("Before.");
		assertThat(repository.findBySlug("retired").orElseThrow().getVisibility()).isEqualTo(PostVisibility.PUBLIC);
		assertThat(repository.findAll()).allMatch(post -> post.getCommitHash().equals("initial"));

		PostFullResyncResult retry = resyncService.resync(postsRoot, "retry", THIRD_SYNCED_AT);
		assertThat(retry.createdCount()).isOne();
		assertThat(retry.updatedCount()).isOne();
		assertThat(retry.deletedCount()).isOne();
		assertThat(repository.findBySlug("changed").orElseThrow().getRawBody()).isEqualTo("After.");
		assertThat(repository.findBySlug("retired").orElseThrow().getVisibility()).isEqualTo(PostVisibility.PRIVATE);
		assertThat(repository.findAll()).allMatch(post -> post.getCommitHash().equals("retry"));
	}

	@Test
	void invalidLastCandidateFailsBeforeAnyUpsertOrRetirement() throws IOException {
		Path keeper = writePost("blog/keeper-post/index.md", "keeper-post", "Keeper body.\n");
		resyncService.resync(postsRoot, "commit-initial", FIRST_SYNCED_AT);
		Files.delete(keeper);
		writePost("blog/a-valid/index.md", "a-valid", "First valid body.\n");
		writePost("blog/b-valid/index.md", "b-valid", "Second valid body.\n");
		writePost("cs/z-invalid/index.md", "z-invalid", "Invalid category path body.\n");

		assertThatThrownBy(() -> resyncService.resync(postsRoot, "commit-invalid", SECOND_SYNCED_AT))
				.isInstanceOf(InvalidPostSourceLayoutException.class)
				.hasMessageContaining("sourcePath=cs/z-invalid/index.md")
				.hasMessageContaining("invariant=category_path_match");

		assertThat(repository.findBySlug("a-valid")).isEmpty();
		assertThat(repository.findBySlug("b-valid")).isEmpty();
		assertThat(repository.count()).isEqualTo(1);
		assertThat(repository.findBySlug("keeper-post")).hasValueSatisfying(post -> {
			assertThat(post.getSyncStatus()).isEqualTo(PostSyncStatus.ACTIVE);
			assertThat(post.getVisibility()).isEqualTo(PostVisibility.PUBLIC);
			assertThat(post.getCommitHash()).isEqualTo("commit-initial");
			assertThat(post.getSyncedAt()).isEqualTo(FIRST_SYNCED_AT);
		});
	}

	@Test
	void sameChecksumReappearanceRestoresLifecycleAndPublicApiVisibility() throws IOException {
		Path restoredPost = writePost("blog/restored-post/index.md", "restored-post", "Restored body.\n");
		writePost("blog/keeper-post/index.md", "keeper-post", "Keeper body.\n");
		resyncService.resync(postsRoot, "commit-initial", FIRST_SYNCED_AT);
		String initialChecksum = repository.findBySlug("restored-post").orElseThrow().getChecksum();

		Files.delete(restoredPost);
		PostFullResyncResult retired = resyncService.resync(postsRoot, "commit-retired", SECOND_SYNCED_AT);

		assertThat(retired.deletedCount()).isEqualTo(1);
		assertThat(repository.findBySlug("restored-post")).hasValueSatisfying(post -> {
			assertThat(post.getSyncStatus()).isEqualTo(PostSyncStatus.DELETED);
			assertThat(post.getVisibility()).isEqualTo(PostVisibility.PRIVATE);
			assertThat(post.getChecksum()).isEqualTo(initialChecksum);
		});
		assertThat(restTemplate.getForEntity("/api/posts/restored-post", String.class).getStatusCode())
				.isEqualTo(HttpStatus.NOT_FOUND);

		writePost("blog/restored-post/index.md", "restored-post", "Restored body.\n");
		PostFullResyncResult restored = resyncService.resync(postsRoot, "commit-restored", THIRD_SYNCED_AT);

		assertThat(restored.updatedCount()).isEqualTo(1);
		assertThat(restored.touchedCount()).isEqualTo(1);
		assertThat(restored.deletedCount()).isZero();
		assertThat(repository.findBySlug("restored-post")).hasValueSatisfying(post -> {
			assertThat(post.getChecksum()).isEqualTo(initialChecksum);
			assertThat(post.getSourceStatus()).isEqualTo(PostSourceStatus.PUBLISHED);
			assertThat(post.getSyncStatus()).isEqualTo(PostSyncStatus.ACTIVE);
			assertThat(post.getVisibility()).isEqualTo(PostVisibility.PUBLIC);
			assertThat(post.getCommitHash()).isEqualTo("commit-restored");
		});
		ResponseEntity<String> listResponse = restTemplate.getForEntity("/api/posts?size=10", String.class);
		ResponseEntity<String> detailResponse = restTemplate.getForEntity(
				"/api/posts/restored-post",
				String.class);
		assertThat(listResponse.getStatusCode()).isEqualTo(HttpStatus.OK);
		assertThat(listResponse.getBody()).contains("restored-post");
		assertThat(detailResponse.getStatusCode()).isEqualTo(HttpStatus.OK);
		assertThat(detailResponse.getBody()).contains("Restored body.");
	}

	private Path writePost(String sourcePath, String slug, String rawBody) throws IOException {
		Path post = postsRoot.resolve(sourcePath);
		Files.createDirectories(post.getParent());
		Files.writeString(post, markdown(slug, rawBody), StandardCharsets.UTF_8);
		return post;
	}

	private static String markdown(String slug, String rawBody) {
		return """
				---
				title: Post %s
				slug: %s
				date: 2026-08-17
				description: A useful post.
				category: blog
				status: published
				tags:
				  - java
				---
				%s""".formatted(slug, slug, rawBody);
	}
}

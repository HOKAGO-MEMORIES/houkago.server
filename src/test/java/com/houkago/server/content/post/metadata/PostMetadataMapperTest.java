package com.houkago.server.content.post.metadata;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.lang.reflect.RecordComponent;
import java.time.LocalDate;
import java.util.Arrays;
import java.util.List;

import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;

import com.houkago.server.content.post.policy.PostSourceStatus;
import com.houkago.server.content.post.policy.PostSyncStatus;
import com.houkago.server.content.post.policy.PostVisibility;
import com.houkago.server.content.post.policy.PostVisibilityPolicy;

class PostMetadataMapperTest {

	private final PostMetadataMapper mapper = new PostMetadataMapper();

	@Test
	void mapsValidPublishedMetadata() {
		PostMetadataMapping result = mapper.map(validInputBuilder()
				.status("published")
				.build());

		assertThat(result.title()).isEqualTo("A post");
		assertThat(result.slug()).isEqualTo("a-post");
		assertThat(result.date()).isEqualTo(LocalDate.of(2026, 7, 2));
		assertThat(result.description()).isEqualTo("A useful post.");
		assertThat(result.category()).isEqualTo("development");
		assertThat(result.sourceStatus()).isEqualTo(PostSourceStatus.PUBLISHED);
		assertThat(result.syncStatus()).isEqualTo(PostSyncStatus.ACTIVE);
		assertThat(result.visibility()).isEqualTo(PostVisibility.PUBLIC);
	}

	@Test
	void rejectsMissingRequiredField() {
		assertThatThrownBy(() -> mapper.map(validInputBuilder().title(null).build()))
				.isInstanceOf(InvalidPostMetadataException.class)
				.hasMessageContaining("title")
				.hasMessageContaining("required");
	}

	@Test
	void rejectsBlankRequiredField() {
		assertThatThrownBy(() -> mapper.map(validInputBuilder().slug("  ").build()))
				.isInstanceOf(InvalidPostMetadataException.class)
				.hasMessageContaining("slug")
				.hasMessageContaining("blank");
	}

	@ParameterizedTest
	@ValueSource(strings = {".", "..", "CS", "Development", "algorithm", "project", "BlOg",
			" x", "a b", "a/b", "a?b", "a#b", "%20", "a\\b", "emoji📗"})
	void rejectsInvalidOrReservedRouteSegments(String slug) {
		assertThatThrownBy(() -> mapper.map(validInputBuilder().slug(slug).build()))
				.isInstanceOf(InvalidPostMetadataException.class)
				.hasMessageContaining("slug");
	}

	@Test
	void normalizesUnicodeSlugsAndCountsCodePointsRatherThanUtf16Units() {
		assertThat(mapper.map(validInputBuilder().slug("cafe\u0301-한글_1.2").build()).slug())
				.isEqualTo("café-한글_1.2");
		String supplementaryLetter = "𐐀";
		String maximumSlug = supplementaryLetter.repeat(200);
		assertThat(mapper.map(validInputBuilder().slug(maximumSlug).build()).slug()).isEqualTo(maximumSlug);
		assertInvalidField(validInputBuilder().slug(maximumSlug + "x"), "slug");
	}

	@Test
	void checksStoredColumnLimitsBeforeTheWritePhase() {
		assertInvalidField(validInputBuilder().title("x".repeat(256)), "title");
		assertInvalidField(validInputBuilder().thumbnail("x".repeat(513)), "thumbnail");
		assertInvalidField(validInputBuilder().series("x".repeat(256)), "series");
		assertInvalidField(validInputBuilder().platform("x".repeat(65)), "platform");
		assertInvalidField(validInputBuilder().problemId("x".repeat(129)), "problemId");
		assertInvalidField(validInputBuilder().date("0999-12-31"), "date");
		assertInvalidField(validInputBuilder().updated("+10000-01-01"), "updated");
		assertInvalidField(validInputBuilder().description("한".repeat(21_846)), "description");
		assertInvalidField(validInputBuilder().tags(List.of("\"".repeat(32_766))), "tags");
		assertInvalidField(validInputBuilder().tags(List.of("   ")), "tags");
		assertInvalidField(validInputBuilder().tags(Arrays.asList("valid", null)), "tags");

		PostMetadataMapping maximum = mapper.map(validInputBuilder()
				.title("📗".repeat(255)).thumbnail("a".repeat(512)).series("s".repeat(255))
				.platform("p".repeat(64)).problemId("i".repeat(128))
				.description("한".repeat(21_845)).tags(List.of("a".repeat(65_531)))
				.date("1000-01-01").updated("9999-12-31").build());
		assertThat(maximum.date()).isEqualTo(LocalDate.of(1000, 1, 1));
	}

	private void assertInvalidField(TestInputBuilder input, String field) {
		assertThatThrownBy(() -> mapper.map(input.build()))
				.isInstanceOf(InvalidPostMetadataException.class)
				.hasMessageContaining(field);
	}

	@Test
	void rejectsInvalidCategory() {
		assertThatThrownBy(() -> mapper.map(validInputBuilder().category("memo").build()))
				.isInstanceOf(InvalidPostMetadataException.class)
				.hasMessageContaining("category");
	}

	@Test
	void normalizesLegacyEditorialCategoriesToDevelopment() {
		assertThat(mapper.map(validInputBuilder().category("project").build()).category())
				.isEqualTo("development");
		assertThat(mapper.map(validInputBuilder().category("blog").build()).category())
				.isEqualTo("development");
	}

	@Test
	void rejectsInvalidStatus() {
		assertThatThrownBy(() -> mapper.map(validInputBuilder().status("private").build()))
				.isInstanceOf(InvalidPostMetadataException.class)
				.hasMessageContaining("status");
	}

	@Test
	void acceptsValidDate() {
		PostMetadataMapping result = mapper.map(validInputBuilder().date("2026-07-02").build());

		assertThat(result.date()).isEqualTo(LocalDate.of(2026, 7, 2));
	}

	@Test
	void rejectsInvalidDate() {
		assertThatThrownBy(() -> mapper.map(validInputBuilder().date("2026-02-30").build()))
				.isInstanceOf(InvalidPostMetadataException.class)
				.hasMessageContaining("date")
				.hasMessageContaining("YYYY-MM-DD");
	}

	@Test
	void acceptsValidUpdatedDate() {
		PostMetadataMapping result = mapper.map(validInputBuilder().updated("2026-07-03").build());

		assertThat(result.updated()).isEqualTo(LocalDate.of(2026, 7, 3));
	}

	@Test
	void rejectsInvalidUpdatedDate() {
		assertThatThrownBy(() -> mapper.map(validInputBuilder().updated("2026/07/03").build()))
				.isInstanceOf(InvalidPostMetadataException.class)
				.hasMessageContaining("updated")
				.hasMessageContaining("YYYY-MM-DD");
	}

	@Test
	void acceptsNullUpdatedDate() {
		PostMetadataMapping result = mapper.map(validInputBuilder().updated(null).build());

		assertThat(result.updated()).isNull();
	}

	@Test
	void draftIsNotPubliclyVisible() {
		PostMetadataMapping result = mapper.map(validInputBuilder().status("draft").build());

		assertThat(result.sourceStatus()).isEqualTo(PostSourceStatus.DRAFT);
		assertThat(result.visibility()).isEqualTo(PostVisibility.PRIVATE);
		assertThat(result.isPubliclyVisible()).isFalse();
	}

	@Test
	void archivedIsNotPubliclyVisible() {
		PostMetadataMapping result = mapper.map(validInputBuilder().status("archived").build());

		assertThat(result.sourceStatus()).isEqualTo(PostSourceStatus.ARCHIVED);
		assertThat(result.visibility()).isEqualTo(PostVisibility.PRIVATE);
		assertThat(result.isPubliclyVisible()).isFalse();
	}

	@Test
	void publishedIsPubliclyVisible() {
		PostMetadataMapping result = mapper.map(validInputBuilder().status("published").build());

		assertThat(result.isPubliclyVisible()).isTrue();
	}

	@Test
	void deletedPostIsNotPubliclyVisible() {
		assertThat(PostVisibilityPolicy.isPubliclyVisible(
				PostSourceStatus.PUBLISHED,
				PostSyncStatus.DELETED,
				PostVisibility.PUBLIC)).isFalse();
	}

	@Test
	void nullTagsBecomeEmptyList() {
		PostMetadataMapping result = mapper.map(validInputBuilder().tags(null).build());

		assertThat(result.tags()).isEmpty();
	}

	@Test
	void featuredNullBecomesFalse() {
		PostMetadataMapping result = mapper.map(validInputBuilder().featured(null).build());

		assertThat(result.featured()).isFalse();
	}

	@Test
	void metadataInputDoesNotContainCommitHashOrChecksum() {
		List<String> componentNames = Arrays.stream(PostMetadataInput.class.getRecordComponents())
				.map(RecordComponent::getName)
				.toList();

		assertThat(componentNames).doesNotContain("commitHash", "commit_hash", "checksum");
	}

	@Test
	void metadataInputDoesNotContainSourceHash() {
		List<String> componentNames = Arrays.stream(PostMetadataInput.class.getRecordComponents())
				.map(RecordComponent::getName)
				.toList();

		assertThat(componentNames).doesNotContain("sourceHash", "source_hash");
	}

	private static TestInputBuilder validInputBuilder() {
		return new TestInputBuilder()
				.title("A post")
				.slug("a-post")
				.date("2026-07-02")
				.description("A useful post.")
				.category("blog")
				.status("published")
				.tags(List.of("blog", "java"))
				.updated(null)
				.thumbnail("./assets/thumbnail.png")
				.series("Houkago")
				.featured(false)
				.platform(null)
				.problemId(null);
	}

	private static class TestInputBuilder {

		private String title;
		private String slug;
		private String date;
		private String description;
		private String category;
		private String status;
		private List<String> tags;
		private String updated;
		private String thumbnail;
		private String series;
		private Boolean featured;
		private String platform;
		private String problemId;

		TestInputBuilder title(String title) {
			this.title = title;
			return this;
		}

		TestInputBuilder slug(String slug) {
			this.slug = slug;
			return this;
		}

		TestInputBuilder date(String date) {
			this.date = date;
			return this;
		}

		TestInputBuilder description(String description) {
			this.description = description;
			return this;
		}

		TestInputBuilder category(String category) {
			this.category = category;
			return this;
		}

		TestInputBuilder status(String status) {
			this.status = status;
			return this;
		}

		TestInputBuilder tags(List<String> tags) {
			this.tags = tags;
			return this;
		}

		TestInputBuilder updated(String updated) {
			this.updated = updated;
			return this;
		}

		TestInputBuilder thumbnail(String thumbnail) {
			this.thumbnail = thumbnail;
			return this;
		}

		TestInputBuilder series(String series) {
			this.series = series;
			return this;
		}

		TestInputBuilder featured(Boolean featured) {
			this.featured = featured;
			return this;
		}

		TestInputBuilder platform(String platform) {
			this.platform = platform;
			return this;
		}

		TestInputBuilder problemId(String problemId) {
			this.problemId = problemId;
			return this;
		}

		PostMetadataInput build() {
			return new PostMetadataInput(
					title,
					slug,
					date,
					description,
					category,
					status,
					tags,
					updated,
					thumbnail,
					series,
					featured,
					platform,
					problemId);
		}
	}
}

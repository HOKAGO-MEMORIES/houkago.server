package com.houkago.server.content.post.asset;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.mockito.Mockito.mock;

import java.io.IOException;
import java.nio.file.Files;
import java.nio.file.Path;
import java.nio.file.attribute.FileTime;
import java.time.Instant;
import java.time.temporal.ChronoUnit;

import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

import com.houkago.server.content.post.preparation.PostCandidatePreflight;
import com.houkago.server.content.post.source.PostSourceCandidateLoader;

class PostAssetRetentionTest {

	@TempDir
	Path root;

	@Test
	void protectsActualPreviousEvenWhenOlderThanEveryOtherRelease() throws IOException {
		Path previous = release("a".repeat(40), 90);
		Path active = release("b".repeat(40), 80);
		Path expired = release("c".repeat(64), 60);
		Path retained = release("d".repeat(40), 30);
		Path recent = release("e".repeat(40), 1);
		activate(previous, 4);
		activate(active, 4);
		assertThat(expired).doesNotExist();
		assertThat(previous).isDirectory();
		assertThat(retained).isDirectory();
		assertThat(recent).isDirectory();
		assertThat(Files.readSymbolicLink(root.resolve("current"))).isEqualTo(root.relativize(active));
		activate(active, 2);
		assertThat(previous).isDirectory();
		assertThat(retained).isDirectory();
		activate(previous, 2);
		assertThat(active).isDirectory();
		assertThat(recent).isDirectory();
		assertThat(retained).doesNotExist();
	}

	@Test
	void leavesUnknownLayoutsLinksAndUnmanagedDataAlone() throws IOException {
		Path previous = release("a".repeat(40), 100);
		Path active = release("b".repeat(40), 50);
		Path unmanaged = release("manual", 40);
		Path extra = release("c".repeat(40), 40);
		Files.writeString(extra.resolve("other"), "preserve");
		age(extra, 40);
		Path nested = release("d".repeat(40), 40);
		Path outside = Files.writeString(root.resolve("outside"), "preserve");
		Files.createSymbolicLink(nested.resolve("posts/link"), outside);
		Path symlink = Files.createSymbolicLink(root.resolve("releases").resolve("e".repeat(40)), unmanaged);
		activate(previous, 2);
		activate(active, 2);
		assertThat(extra.resolve("other")).exists();
		assertThat(unmanaged).isDirectory();
		assertThat(nested.resolve("posts/link")).isSymbolicLink();
		assertThat(outside).hasContent("preserve");
		assertThat(symlink).isSymbolicLink();
	}

	@Test
	void skipsFirstActivationDisabledRetentionAndUncertainCurrent() throws IOException {
		Path oldest = release("a".repeat(40), 90);
		Path first = release("b".repeat(40), 60);
		Path second = release("c".repeat(40), 30);
		activate(first, 2);
		assertThat(oldest).isDirectory();
		activate(second, 0);
		PostAssetRetention.afterActivation(root, first.getFileName().toString(), root.relativize(second), 2);
		assertThat(oldest).isDirectory();
		assertThatThrownBy(() -> new PostPublicAssetSnapshotProperties().setRetainGenerations(1))
				.isInstanceOf(IllegalArgumentException.class);
	}

	private Path release(String name, int days) throws IOException {
		Path path = root.resolve("releases").resolve(name);
		Files.createDirectories(path.resolve("posts/sample"));
		Files.writeString(path.resolve("posts/sample/image.png"), "fixture");
		age(path, days);
		return path;
	}

	private void age(Path path, int days) throws IOException {
		Files.setLastModifiedTime(path, FileTime.from(Instant.now().minus(days, ChronoUnit.DAYS)));
	}

	private void activate(Path path, int retain) {
		PostPublicAssetSnapshotProperties properties = new PostPublicAssetSnapshotProperties();
		properties.setAction("activate");
		properties.setAssetRoot(root.toString());
		properties.setGenerationId(path.getFileName().toString());
		properties.setRetainGenerations(retain);
		new PostPublicAssetSnapshotRunner(mock(PostSourceCandidateLoader.class), mock(PostCandidatePreflight.class),
				new PostPublicAssetSnapshotPublisher(), properties).run(null);
	}
}

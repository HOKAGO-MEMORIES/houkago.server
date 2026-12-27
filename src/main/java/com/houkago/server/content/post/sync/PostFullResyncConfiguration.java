package com.houkago.server.content.post.sync;

import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.context.annotation.Profile;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

import com.houkago.server.content.post.preparation.PostCandidatePreflight;
import com.houkago.server.content.post.readmodel.PostReadModelRetirementService;
import com.houkago.server.content.post.readmodel.PostReadModelUpsertService;
import com.houkago.server.content.post.source.PostSourceCandidateLoader;

@Configuration(proxyBeanMethods = false)
@Profile("!asset-sync")
public class PostFullResyncConfiguration {

	@Bean
	PostFullResyncService postFullResyncService(
			PostSourceCandidateLoader candidateLoader,
			PostCandidatePreflight candidatePreflight,
			PostReadModelUpsertService upsertService,
			PostReadModelRetirementService retirementService,
			PlatformTransactionManager transactionManager) {
		return new PostFullResyncService(candidateLoader, candidatePreflight, upsertService, retirementService,
				new TransactionTemplate(transactionManager));
	}
}

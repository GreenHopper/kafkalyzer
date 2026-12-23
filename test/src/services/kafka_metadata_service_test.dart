import 'package:kafkalyzer/src/rust/api/kafka_metadata.dart' as api;
import 'package:kafkalyzer/src/rust/api/kafka_types.dart';
import 'package:kafkalyzer/src/rust/frb_generated.dart';
import 'package:kafkalyzer/src/services/kafka_metadata_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mockito/mockito.dart';

import '../rust/api/rust_mocks.mocks.dart';

void main() {
  late MockKafkalyzerRustLibApi mockApi;

  setUpAll(() {
    mockApi = MockKafkalyzerRustLibApi();
    KafkalyzerRustLib.initMock(api: mockApi);
  });

  tearDownAll(() {
    KafkalyzerRustLib.dispose();
  });

  setUp(() {
    reset(mockApi);
  });

  const profile = ClusterProfile(
    name: 'test',
    bootstrapServers: 'localhost:9092',
    tlsVerification: TlsVerification.enabled,
  );

  group('KafkaMetadataService', () {
    test('validateConnection delegates to API', () async {
      when(
        mockApi.crateApiKafkaMetadataValidateConnection(profile: profile),
      ).thenAnswer((_) async => true);

      final service = KafkaMetadataService();
      final result = await service.validateConnection(profile: profile);

      expect(result, isTrue);
      verify(
        mockApi.crateApiKafkaMetadataValidateConnection(profile: profile),
      ).called(1);
    });

    test('fetchTopics delegates to API', () async {
      final topics = [
        const api.TopicMetadata(
          name: 'topic1',
          partitionCount: 1,
          replicationFactor: 1,
        ),
      ];
      when(
        mockApi.crateApiKafkaMetadataFetchTopics(profile: profile),
      ).thenAnswer((_) async => topics);

      final service = KafkaMetadataService();
      final result = await service.fetchTopics(profile: profile);

      expect(result, topics);
      verify(
        mockApi.crateApiKafkaMetadataFetchTopics(profile: profile),
      ).called(1);
    });

    test('fetchConsumerLags delegates to API', () async {
      final lags = [
        const ConsumerGroupLag(
          groupId: 'g1',
          state: 'Stable',
          protocolType: 'consumer',
          partitionLags: [],
          membersCount: 1,
          topicsCount: 1,
          members: [],
          unassignedPartitions: [],
          ownershipKnown: true,
        ),
      ];
      when(
        mockApi.crateApiKafkaMetadataFetchConsumerLags(profile: profile),
      ).thenAnswer((_) async => lags);

      final service = KafkaMetadataService();
      final result = await service.fetchConsumerLags(profile: profile);

      expect(result, lags);
      verify(
        mockApi.crateApiKafkaMetadataFetchConsumerLags(profile: profile),
      ).called(1);
    });

    test('fetchConsumerGroups delegates to API', () async {
      final groups = [
        const ConsumerGroupLag(
          groupId: 'g1',
          state: 'Stable',
          protocolType: 'consumer',
          partitionLags: [],
          membersCount: 1,
          topicsCount: 1,
          members: [],
          unassignedPartitions: [],
          ownershipKnown: true,
        ),
      ];
      when(
        mockApi.crateApiKafkaMetadataFetchConsumerGroups(profile: profile),
      ).thenAnswer((_) async => groups);

      final service = KafkaMetadataService();
      final result = await service.fetchConsumerGroups(profile: profile);

      expect(result, groups);
      verify(
        mockApi.crateApiKafkaMetadataFetchConsumerGroups(profile: profile),
      ).called(1);
    });

    test('fetchConsumerGroupLag delegates to API', () async {
      const lag = ConsumerGroupLag(
        groupId: 'g1',
        state: 'Stable',
        protocolType: 'consumer',
        partitionLags: [],
        membersCount: 1,
        topicsCount: 1,
        members: [],
        unassignedPartitions: [],
        ownershipKnown: true,
      );
      when(
        mockApi.crateApiKafkaMetadataFetchConsumerGroupLag(
          profile: profile,
          groupId: 'g1',
        ),
      ).thenAnswer((_) async => lag);

      final service = KafkaMetadataService();
      final result = await service.fetchConsumerGroupLag(
        profile: profile,
        groupId: 'g1',
      );

      expect(result, lag);
      verify(
        mockApi.crateApiKafkaMetadataFetchConsumerGroupLag(
          profile: profile,
          groupId: 'g1',
        ),
      ).called(1);
    });

    test('fetchConsumerGroupLags delegates to API', () async {
      const lags = [
        ConsumerGroupLag(
          groupId: 'g1',
          state: 'Empty',
          protocolType: 'consumer',
          partitionLags: [],
          membersCount: 0,
          topicsCount: 1,
          members: [],
          unassignedPartitions: [],
          ownershipKnown: false,
        ),
      ];
      when(
        mockApi.crateApiKafkaMetadataFetchConsumerGroupLags(
          profile: profile,
          groupIds: ['g1'],
        ),
      ).thenAnswer((_) async => lags);

      final service = KafkaMetadataService();
      final result = await service.fetchConsumerGroupLags(
        profile: profile,
        groupIds: ['g1'],
      );

      expect(result, lags);
      verify(
        mockApi.crateApiKafkaMetadataFetchConsumerGroupLags(
          profile: profile,
          groupIds: ['g1'],
        ),
      ).called(1);
    });

    test('streamConsumerGroupLags delegates to API', () async {
      const batch = [
        ConsumerGroupLag(
          groupId: 'g1',
          state: 'Empty',
          protocolType: 'consumer',
          partitionLags: [],
          membersCount: 0,
          topicsCount: 1,
          members: [],
          unassignedPartitions: [],
          ownershipKnown: false,
        ),
      ];
      when(
        mockApi.crateApiKafkaMetadataStreamConsumerGroupLags(
          request: anyNamed('request'),
        ),
      ).thenAnswer((_) => Stream.value(batch));

      final service = KafkaMetadataService();
      final result = await service
          .streamConsumerGroupLags(
            profile: profile,
            groupIds: ['g1'],
            maxConcurrency: 4,
            chunkSize: 20,
          )
          .toList();

      expect(result, [batch]);
      verify(
        mockApi.crateApiKafkaMetadataStreamConsumerGroupLags(
          request: anyNamed('request'),
        ),
      ).called(1);
    });

    test('fetchClusterOverview delegates to api', () async {
      const overview = api.ClusterOverview(
        brokers: [api.BrokerEndpoint(id: 1, host: 'b1', port: 9092)],
        clusterId: 'cid',
        controllerId: 1,
      );
      when(
        mockApi.crateApiKafkaMetadataFetchClusterOverview(profile: profile),
      ).thenAnswer((_) async => overview);

      final service = KafkaMetadataService();
      final result = await service.fetchClusterOverview(profile: profile);

      expect(result, overview);
      verify(
        mockApi.crateApiKafkaMetadataFetchClusterOverview(profile: profile),
      ).called(1);
    });

    test('fetchTopicTimeRange delegates to api', () async {
      const range = api.TopicTimeRange(
        oldest: null,
        newest: null,
        partitionsTotal: 2,
        partitionsEmpty: 2,
        oldestKnown: 0,
        newestKnown: 0,
        allEmpty: true,
        probes: [],
      );
      when(
        mockApi.crateApiKafkaMetadataFetchTopicTimeRange(
          profile: profile,
          topic: 'orders',
        ),
      ).thenAnswer((_) async => range);

      final service = KafkaMetadataService();
      final result = await service.fetchTopicTimeRange(
        profile: profile,
        topic: 'orders',
      );

      expect(result, range);
      verify(
        mockApi.crateApiKafkaMetadataFetchTopicTimeRange(
          profile: profile,
          topic: 'orders',
        ),
      ).called(1);
    });
  });
}
